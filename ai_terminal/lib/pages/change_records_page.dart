import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/constants.dart';
import '../core/ui_text.dart';
import '../core/theme_colors.dart';
import '../l10n/app_localizations.dart';
import '../models/change_record.dart';
import '../providers/app_providers.dart';
import '../services/change_record_service.dart';
import '../services/task_rollback.dart';
import '../services/command_executor.dart';
import '../providers/terminal_provider.dart' as tp;
import '../core/app_toast.dart';

/// 变更台账页面 — 展示修改性命令历史，支持回滚
class ChangeRecordsPage extends ConsumerStatefulWidget {
  final String? hostId;

  const ChangeRecordsPage({super.key, this.hostId});

  @override
  ConsumerState<ChangeRecordsPage> createState() => _ChangeRecordsPageState();
}

class _ChangeRecordsPageState extends ConsumerState<ChangeRecordsPage> {
  List<ChangeRecord> _records = [];
  String? _filterHostId;
  bool _showOnlyRollbackable = false;

  @override
  void initState() {
    super.initState();
    _filterHostId = widget.hostId;
    _loadRecords();
  }

  void _loadRecords() {
    if (_filterHostId != null) {
      _records = ChangeRecordService.getHistory(_filterHostId!, limit: 200);
    } else {
      _records = ChangeRecordService.getAllHistory(limit: 200);
    }
    if (_showOnlyRollbackable) {
      _records =
          _records.where((r) => r.isRollbackable && !r.rolledBack).toList();
    }
    setState(() {});
  }

  Color _typeColor(ChangeType type) {
    final tc = ThemeColors.of(context);
    // 统一走设计 token：ok / warn / error 表语义，brand（青）和 gold（金）
    // 表中性分类。原来这套是 cKleinBlue / cChineseRed / cLimeGreen /
    // cHermesOrange / cViolet 五个旧色，和石墨青配色阶梯完全不同一套语言。
    switch (type) {
      case ChangeType.install:
        return tc.ok;
      case ChangeType.uninstall:
        return tc.error;
      case ChangeType.startService:
        return tc.ok;
      case ChangeType.stopService:
        return tc.warn;
      case ChangeType.restartService:
        return tc.warn;
      case ChangeType.permission:
        return tc.gold;
      case ChangeType.fileOperation:
        return tc.brand;
      case ChangeType.modifyConfig:
        return tc.gold;
      case ChangeType.other:
        return tc.textSub;
    }
  }

  IconData _typeIcon(ChangeType type) {
    switch (type) {
      case ChangeType.install:
        return Icons.download;
      case ChangeType.uninstall:
        return Icons.delete_outline;
      case ChangeType.startService:
        return Icons.play_arrow;
      case ChangeType.stopService:
        return Icons.stop;
      case ChangeType.restartService:
        return Icons.refresh;
      case ChangeType.permission:
        return Icons.lock;
      case ChangeType.fileOperation:
        return Icons.file_copy_outlined;
      case ChangeType.modifyConfig:
        return Icons.settings;
      case ChangeType.other:
        return Icons.history;
    }
  }

  String _typeLabel(ChangeType type) {
    final l10n = AppLocalizations.of(context)!;
    switch (type) {
      case ChangeType.install:
        return l10n.changeRecordTypeInstall;
      case ChangeType.uninstall:
        return l10n.changeRecordTypeUninstall;
      case ChangeType.startService:
        return l10n.changeRecordTypeStartService;
      case ChangeType.stopService:
        return l10n.changeRecordTypeStopService;
      case ChangeType.restartService:
        return l10n.changeRecordTypeRestartService;
      case ChangeType.permission:
        return l10n.changeRecordTypePermission;
      case ChangeType.fileOperation:
        return l10n.changeRecordTypeFileOperation;
      case ChangeType.modifyConfig:
        return l10n.changeRecordTypeModifyConfig;
      case ChangeType.other:
        return l10n.changeRecordTypeOther;
    }
  }

  String _formatTime(DateTime dt) {
    return '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
  }

  void _confirmRollback(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final host = ref.read(hostsProvider.notifier).getHostById(record.hostId);
    final hostName = host?.name ?? record.hostId;
    // 本机文件还原没有 shell 回滚命令：照远程分支渲染会出现"在服务器 local 上
    // 执行"加一个空命令框，用户看不出将要发生什么。
    final isLocalRestore = record.isLocalFileRestore;

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(l10n.changeRecordConfirmRollback,
            style: TextStyle(
                color: tc.textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w600)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
                isLocalRestore
                    ? l10n.changeRecordRestoreLocalFile
                    : l10n.changeRecordRollbackOnHost(hostName),
                style: TextStyle(color: tc.textSub, fontSize: fSmall)),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: tc.bg,
                borderRadius: BorderRadius.circular(rXSmall),
              ),
              child: SelectableText(
                isLocalRestore
                    ? record.rollbackHint
                    : (record.rollbackCommand ?? ''),
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: fMono,
                  color: tc.terminalGreen,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(l10n.changeRecordOriginalCommand(record.command),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
                maxLines: 2,
                overflow: TextOverflow.ellipsis),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel, style: TextStyle(color: tc.textSub)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: tc.warn,
              foregroundColor: tc.onAccent,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _executeRollback(record);
            },
            child: Text(l10n.changeRecordConfirmRollback),
          ),
        ],
      ),
    );
  }

  Future<void> _executeRollback(ChangeRecord record) async {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    if (!record.isRollbackable) {
      showTopSnackBar(
        context,
        SnackBar(
            content: Text(l10n.changeRecordNotRollbackable),
            behavior: SnackBarBehavior.floating),
      );
      return;
    }

    // 本机文件还原不经过 executor，不需要主机在线
    final isLocalRestore = record.isLocalFileRestore;
    CommandExecutor? executor;
    if (!isLocalRestore) {
      // 查找该主机的 SSHService
      final tabs = ref.read(tp.terminalProvider).tabs;
      tp.TerminalTab? targetTab;
      for (final tab in tabs) {
        if (tab.hostId == record.hostId && tab.isConnected) {
          targetTab = tab;
          break;
        }
      }

      if (targetTab == null || targetTab.service == null) {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(l10n.changeRecordHostNotConnected(record.hostId)),
            backgroundColor: tc.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      executor = targetTab.service!;
    }

    showTopSnackBar(
      context,
      SnackBar(
        content: Text(l10n.changeRecordRollingBack(record.rollbackHint)),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );

    try {
      final result = await ChangeRecordService.executeRollback(
        record,
        executor,
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (result == null) {
        showTopSnackBar(
          context,
          SnackBar(
              content: Text(l10n.changeRecordRollbackFailedNoExec),
              backgroundColor: tc.error,
              behavior: SnackBarBehavior.floating),
        );
        return;
      }
      if (result.success) {
        showTopSnackBar(
          context,
          SnackBar(
            content:
                Text(l10n.changeRecordRollbackSuccess(record.rollbackHint)),
            backgroundColor: tc.ok,
            behavior: SnackBarBehavior.floating,
          ),
        );
        _loadRecords();
      } else {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(l10n.changeRecordRollbackFailed(result.stderr)),
            backgroundColor: tc.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      showTopSnackBar(
        context,
        SnackBar(
          content: Text(l10n.changeRecordRollbackError(e.toString())),
          backgroundColor: tc.error,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// 任务级回滚（§7）：把"一次任务"的所有变更逆序撤销。
  ///
  /// 为什么不复用 [_executeRollback] 循环调用：单条回滚只管"这一步能不能撤"，
  /// 而任务回滚要保证**顺序**（逆序）、**前置校验**（用户手工改过的跳过）、
  /// **失败即停**（不硬滚）—— 这些是流程约束，散在 UI 循环里必然漏。
  Future<void> _executeTaskRollback(
      List<ChangeRecord> inExecutionOrder, String taskId) async {
    final l10n = AppLocalizations.of(context)!;

    final task = TaskRollback(
      taskId: taskId,
      changes: inExecutionOrder,
      executorResolver: (hostId) async {
        final tabs = ref.read(tp.terminalProvider).tabs;
        for (final tab in tabs) {
          if (tab.hostId == hostId && tab.isConnected && tab.service != null) {
            return tab.service;
          }
        }
        return null;
      },
      // 状态探测用默认实现：本机文件比 mtime，远端如实报 unknown
    );

    showTopSnackBar(context,
      SnackBar(
        content: Text(UiText.t('正在逆序回滚本任务的变更…', 'Rolling back this task in reverse order…')),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );

    TaskRollbackReport report;
    try {
      report = await task.execute();
    } catch (e) {
      if (!mounted) return;
      showTopSnackBar(context,
        SnackBar(
          content: Text(l10n.changeRecordRollbackError(e.toString())),
          backgroundColor: cDanger,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    if (!mounted) return;

    _loadRecords();

    // 报告必须分账：回滚了几步、跳过几步（为什么）、还剩几步。
    // 把它们压成一句"回滚成功"会在"跳过 3 步"时变成假消息。
    final parts = <String>[];
    if (report.reverted > 0) {
      parts.add(UiText.t('已回滚 ${report.reverted} 步',
          '${report.reverted} step(s) reverted'));
    }
    if (report.skippedIrreversible > 0) {
      parts.add(UiText.t('${report.skippedIrreversible} 步不可逆已跳过',
          '${report.skippedIrreversible} irreversible step(s) skipped'));
    }
    if (report.skippedUserModified > 0) {
      parts.add(UiText.t('${report.skippedUserModified} 步已被你手工改过，未覆盖',
          '${report.skippedUserModified} step(s) edited by you; left untouched'));
    }
    if (report.skippedAlreadyRolledBack > 0) {
      parts.add(UiText.t('${report.skippedAlreadyRolledBack} 步此前已回滚',
          '${report.skippedAlreadyRolledBack} already rolled back'));
    }
    // 远端文件、已消失的目标都只能"按记录内容回滚"，没法先核验当前状态。
    // 报告里算了这一笔就必须说出来 —— 否则等于替一个不确定的前提背书。
    if (report.unverified > 0) {
      parts.add(UiText.t(
          '${report.unverified} 步未能核验当前状态（按记录直接回滚）',
          '${report.unverified} step(s) rolled back without verifying current state'));
    }
    if (report.remaining > 0) {
      parts.add(UiText.t('${report.remaining} 步未处理',
          '${report.remaining} step(s) not processed'));
    }
    final summary = parts.isEmpty
        ? UiText.t('没有可回滚的变更', 'Nothing to roll back')
        : parts.join(UiText.zh ? '，' : ', ');

    final failed = report.failures.isNotEmpty;
    showTopSnackBar(context,
      SnackBar(
        content: Text(failed ? '$summary · ${report.failures.first}' : summary),
        backgroundColor: failed ? cDanger : (report.reverted > 0 ? cSuccess : cWarning),
        duration: Duration(seconds: failed ? 6 : 3),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _confirmTaskRollback(List<ChangeRecord> inExecutionOrder, String taskId) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(
          UiText.t('回滚这次任务的全部变更？', 'Roll back every change of this task?'),
          style: TextStyle(color: tc.textMain, fontSize: fBody, fontWeight: FontWeight.w600),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              UiText.t(
                '将按逆序逐条撤销（先撤最后一步）。你在这之后手工改过的文件会被跳过，'
                    '不可逆的步骤会跳过并单独列出 —— 不会假装全部回滚成功。',
                'Changes are undone in reverse order (last step first). Files you edited '
                    'afterwards are skipped, irreversible steps are skipped and listed — '
                    'we never pretend everything was rolled back.',
              ),
              style: TextStyle(color: tc.textSub, fontSize: fSmall),
            ),
            const SizedBox(height: 8),
            for (final r in inExecutionOrder.reversed.take(5))
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  '· ${r.command.length > 70 ? '${r.command.substring(0, 70)}…' : r.command}',
                  style: TextStyle(
                    fontFamily: 'JetBrainsMono',
                    fontFamilyFallback: kMonoFontFallback,
                    fontSize: fMicro,
                    color: r.isRollbackable ? tc.textMuted : tc.warn,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (inExecutionOrder.length > 5)
              Text(
                UiText.t('…等共 ${inExecutionOrder.length} 步',
                    '…${inExecutionOrder.length} steps in total'),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel, style: TextStyle(color: tc.textSub)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: cWarning,
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _executeTaskRollback(inExecutionOrder, taskId);
            },
            child: Text(UiText.t('逆序回滚', 'Roll back')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(_filterHostId != null
            ? l10n.changeRecordTitle
            : l10n.changeRecordAllTitle),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.filter_list, size: 20),
            onSelected: (value) {
              switch (value) {
                case 'all':
                  _showOnlyRollbackable = false;
                  _filterHostId = null;
                  break;
                case 'rollbackable':
                  _showOnlyRollbackable = true;
                  break;
                case 'thisHost':
                  _filterHostId = widget.hostId;
                  _showOnlyRollbackable = false;
                  break;
              }
              _loadRecords();
            },
            itemBuilder: (ctx) => [
              PopupMenuItem(
                  value: 'all', child: Text(l10n.changeRecordFilterAll)),
              PopupMenuItem(
                  value: 'rollbackable',
                  child: Text(l10n.changeRecordFilterRollbackable)),
              if (widget.hostId != null)
                PopupMenuItem(
                    value: 'thisHost',
                    child: Text(l10n.changeRecordFilterThisHost)),
            ],
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: _records.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.history, size: 48, color: tc.textMuted),
                      const SizedBox(height: 8),
                      Text(l10n.changeRecordEmpty,
                          style: TextStyle(color: tc.textSub, fontSize: fBody)),
                      const SizedBox(height: 4),
                      Text(l10n.changeRecordEmptyHint,
                          style:
                              TextStyle(color: tc.textMuted, fontSize: fSmall)),
                    ],
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(pStandard),
                  children: _buildGroupedCards(),
                ),
        ),
      ),
    );
  }

  /// WP2: 同一 Agent 任务产生的变更聚成一组，任务之间用分隔头标记。
  /// 没有 taskId 的历史记录保持原样（旧数据不能因为新分组逻辑消失）。
  List<Widget> _buildGroupedCards() {
    final widgets = <Widget>[];
    String? currentTask;
    for (final record in _records) {
      if (record.taskId != null && record.taskId != currentTask) {
        currentTask = record.taskId;
        widgets.add(_buildTaskHeader(record.taskId!));
      } else if (record.taskId == null) {
        currentTask = null;
      }
      widgets.add(_buildRecordCard(record));
    }
    return widgets;
  }

  Widget _buildTaskHeader(String taskId) {
    final tc = ThemeColors.of(context);
    final shortId = taskId.length <= 8 ? taskId : taskId.substring(0, 8);
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 6, left: 2),
      child: Row(
        children: [
          Icon(Icons.auto_awesome, size: 11, color: tc.brand),
          const SizedBox(width: 4),
          Text(
            '${UiText.t('任务', 'Task')} · $shortId',
            style: TextStyle(
              fontSize: fMicro,
              color: tc.brand,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(child: Divider(color: tc.border, height: 1)),
        ],
      ),
    );
  }

  /// 把台账按"一次任务"分组：同一 conversationId 的多条变更属于同一次任务。
  ///
  /// 两件事分两个来源，别混：
  /// - **步骤**：该任务的全量变更（执行顺序）。必须来自未筛选的缓存 ——
  ///   页面可能正开着"只看可回滚"或"只看某主机"，用过滤后的列表会让步数
  ///   偏小，更糟的是"回滚本任务"只回滚了被筛出来的那几台。
  /// - **入口位置**：只在**当前列表里**该任务最新那条上挂按钮，否则同一任务
  ///   会冒出 N 个入口；也不能按全量最新那条判定，否则筛选把最新那条藏起来后
  ///   按钮就彻底消失了。
  ({List<ChangeRecord> steps, bool isTaskHead}) _taskGroupOf(ChangeRecord record) {
    final convId = record.conversationId;
    if (convId == null || convId.isEmpty) {
      return (steps: [record], isTaskHead: false);
    }
    final steps = ChangeRecordService.getTaskSteps(convId);
    final visible = _records.where((r) => r.conversationId == convId);
    return (
      steps: steps.isEmpty ? [record] : steps,
      isTaskHead: visible.isNotEmpty && visible.first.id == record.id,
    );
  }

  Widget _buildRecordCard(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final host = ref.read(hostsProvider.notifier).getHostById(record.hostId);
    final hostName = host?.name ?? record.hostId;
    final typeColor = _typeColor(record.type);
    final taskGroup = _taskGroupOf(record);

    return Card(
      color: tc.card,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rCard),
        side: BorderSide(color: tc.border),
      ),
      child: Padding(
        padding: const EdgeInsets.all(pCompact),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 头部：类型 + 时间 + 状态
            Row(
              children: [
                Icon(_typeIcon(record.type), size: 14, color: typeColor),
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: typeColor.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(rXSmall),
                    border: Border.all(color: typeColor.withValues(alpha: 0.2)),
                  ),
                  child: Text(
                    _typeLabel(record.type),
                    style: TextStyle(
                      fontSize: fMicro,
                      color: typeColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (record.rolledBack)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: tc.textSub.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(rXSmall),
                    ),
                    child: Text(
                      l10n.changeRecordRolledBack,
                      style: TextStyle(
                          fontSize: fMicro,
                          color: tc.textSub,
                          fontWeight: FontWeight.w500),
                    ),
                  ),
                const Spacer(),
                Text(_formatTime(record.timestamp),
                    style: TextStyle(
                        fontSize: fMicro,
                        color: tc.textMuted,
                        fontFamily: 'JetBrainsMono',
                        fontFamilyFallback: kMonoFontFallback)),
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: (record.success ? tc.ok : tc.error)
                        .withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(rXSmall),
                  ),
                  child: Text(
                    record.success
                        ? l10n.changeRecordSuccess
                        : l10n.changeRecordFailed,
                    style: TextStyle(
                      fontSize: fMicro,
                      color: record.success ? tc.ok : tc.error,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            // 命令
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: tc.bg,
                borderRadius: BorderRadius.circular(rXSmall),
              ),
              child: SelectableText(
                record.command,
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: fMono,
                  color: tc.terminalGreen,
                ),
              ),
            ),
            // 主机名 + 回滚按钮
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(Icons.dns_outlined, size: 10, color: tc.textMuted),
                const SizedBox(width: 4),
                Text(hostName,
                    style: TextStyle(fontSize: fMicro, color: tc.textMuted)),
                const Spacer(),
                // 任务级入口：只在同一次任务的最新一条上出现，且任务不止一步。
                // 单步任务没必要多一个按钮 —— 下面的单条回滚就够了。
                if (taskGroup.isTaskHead && taskGroup.steps.length > 1)
                  TextButton.icon(
                    onPressed: () => _confirmTaskRollback(
                        taskGroup.steps, record.conversationId ?? record.id),
                    icon: const Icon(Icons.history_toggle_off, size: 14),
                    label: Text(
                      UiText.t('回滚本任务 ${taskGroup.steps.length} 步',
                          'Roll back this task (${taskGroup.steps.length})'),
                      style: const TextStyle(fontSize: fMicro),
                    ),
                    style: TextButton.styleFrom(
                      foregroundColor: cDanger,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                if (record.isRollbackable && !record.rolledBack && record.success)
                  TextButton.icon(
                    onPressed: () => _confirmRollback(record),
                    icon: const Icon(Icons.undo, size: 14),
                    label: Text(l10n.changeRecordRollbackButton,
                        style: const TextStyle(fontSize: fMicro)),
                    style: TextButton.styleFrom(
                      foregroundColor: tc.warn,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 0),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
