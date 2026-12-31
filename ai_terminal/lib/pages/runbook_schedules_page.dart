import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../core/safety_guard.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/agent_permission_mode.dart';
import '../models/host_config.dart';
import '../models/runbook.dart';
import '../models/runbook_schedule.dart';
import '../providers/app_providers.dart';
import '../providers/runbook_provider.dart';
import '../providers/runbook_scheduler_provider.dart';
import '../services/daos.dart';
import '../services/runbook_scheduler.dart';
import '../widgets/instrument.dart';
import '../widgets/runbook_icon.dart';

const _uuid = Uuid();

/// 定时 Runbook 页面（WP7）
///
/// 列表展示频率/主机/下次执行/最近结果，支持启用开关、立即运行、编辑、历史。
/// 调度只在 App 运行期间生效（桌面端优先），页面顶部明确提示。
class RunbookSchedulesPage extends ConsumerStatefulWidget {
  const RunbookSchedulesPage({super.key});

  @override
  ConsumerState<RunbookSchedulesPage> createState() =>
      _RunbookSchedulesPageState();
}

class _RunbookSchedulesPageState extends ConsumerState<RunbookSchedulesPage> {
  List<RunbookSchedule> _schedules = [];
  bool _loading = true;
  final Set<String> _busy = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final list = await RunbookSchedulesDao.getAll();
      if (!mounted) return;
      setState(() {
        _schedules = list;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  String _runbookName(String id) {
    return RunbooksDao.getCachedById(id)?.name ?? id;
  }

  String _formatTime(DateTime? time) {
    if (time == null) return '—';
    final now = DateTime.now();
    final diff = time.difference(now);
    final abs = diff.abs();
    final rel = abs.inDays > 0
        ? '${abs.inDays}天${abs.inHours % 24}小时'
        : abs.inHours > 0
            ? '${abs.inHours}小时${abs.inMinutes % 60}分'
            : '${abs.inMinutes}分';
    return diff.isNegative ? '$rel前' : '$rel后';
  }

  Future<void> _toggle(RunbookSchedule s, bool enabled) async {
    await RunbookSchedulesDao.setEnabled(s.id, enabled);
    await _load();
  }

  Future<void> _delete(RunbookSchedule s) async {
    final tc = ThemeColors.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(UiText.t('删除定时任务', 'Delete schedule'),
            style: TextStyle(color: tc.textMain, fontSize: fBody)),
        content: Text(
          UiText.form('删除「{v1}」的定时配置及执行历史？', 'Delete the schedule and run history for "{v1}"?', {'v1': _runbookName(s.runbookId)}),
          style: TextStyle(color: tc.textSub, fontSize: fSmall),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: tc.error, foregroundColor: tc.onAccent),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(UiText.t('删除', 'Delete')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await RunbookSchedulesDao.delete(s.id);
    await _load();
  }

  Future<void> _edit([RunbookSchedule? existing]) async {
    final saved = await showDialog<RunbookSchedule>(
      context: context,
      builder: (_) => _ScheduleEditorDialog(schedule: existing),
    );
    if (saved != null) await _load();
  }

  Future<void> _runNow(RunbookSchedule s) async {
    final runbook = RunbooksDao.getCachedById(s.runbookId);
    if (runbook == null) {
      _toast(UiText.t('Runbook 已被删除，无法执行',
          'Runbook was deleted; cannot run'));
      return;
    }
    var approved = false;
    if (runbook.type == RunbookType.command) {
      final content = runbook.resolveContent(s.variables);
      if (SafetyGuard.check(content) != SafetyLevel.safe &&
          s.permissionMode != AgentPermissionMode.fullAuto) {
        final tc = ThemeColors.of(context);
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(UiText.t('确认执行写操作', 'Confirm write operation'),
                style: TextStyle(color: tc.textMain, fontSize: fBody)),
            content: SizedBox(
              width: 560,
              child: SelectableText(
                content,
                style: TextStyle(
                  color: tc.terminalGreen,
                  fontSize: fMono,
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(UiText.t('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(UiText.t('执行', 'Run')),
              ),
            ],
          ),
        );
        if (ok != true) return;
        approved = true;
      }
    }
    setState(() => _busy.add(s.id));
    try {
      final record = await ref
          .read(runbookSchedulerProvider)
          .runNow(s, approved: approved);
      await _load();
      final msg = '${record.statusLabel}'
          '${record.error == null ? '' : '：${record.error}'}';
      _toast(msg);
    } catch (e) {
      _toast(UiText.form('执行失败: {e}', 'Run failed: {e}', {'e': e}));
    } finally {
      if (mounted) setState(() => _busy.remove(s.id));
    }
  }

  Future<void> _showHistory(RunbookSchedule s) async {
    final runs = await RunbookRunsDao.getBySchedule(s.id, limit: 30);
    if (!mounted) return;
    final tc = ThemeColors.of(context);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '${UiText.t('执行历史', 'Run history')} · ${_runbookName(s.runbookId)}',
          style: TextStyle(color: tc.textMain, fontSize: fBody),
        ),
        content: SizedBox(
          width: 680,
          height: 420,
          child: runs.isEmpty
              ? Center(
                  child: Text(UiText.t('还没有执行记录', 'No runs yet'),
                      style: TextStyle(color: tc.textSub, fontSize: fSmall)),
                )
              : ListView.separated(
                  itemCount: runs.length,
                  separatorBuilder: (_, __) => Divider(
                      height: 1, color: tc.border),
                  itemBuilder: (_, index) {
                    final run = runs[index];
                    final color = run.status == RunbookRunStatus.success
                        ? tc.ok
                        : run.status == RunbookRunStatus.started
                            ? tc.run
                            : run.status == RunbookRunStatus.pendingApproval
                                ? tc.warn
                                : tc.error;
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: pSmall),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: run.status == RunbookRunStatus.success
                                      ? tc.okBg
                                      : run.status == RunbookRunStatus.started
                                          ? tc.runBg
                                          : run.status ==
                                                  RunbookRunStatus.pendingApproval
                                              ? tc.warnBg
                                              : tc.errorBg,
                                  borderRadius:
                                      BorderRadius.circular(rXSmall),
                                ),
                                child: Text(run.statusLabel,
                                    style: TextStyle(
                                        color: color,
                                        fontSize: fMicro,
                                        fontWeight: FontWeight.w600)),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                run.startedAt.toString().substring(0, 19),
                                style: TextStyle(
                                    color: tc.textSub, fontSize: fMicro),
                              ),
                              if (run.notified) ...[
                                const SizedBox(width: 8),
                                Icon(Icons.notifications_active_outlined,
                                    size: 12, color: tc.ok),
                                const SizedBox(width: 2),
                                Text(
                                  UiText.t('已通知', 'Notified'),
                                  style: TextStyle(
                                      color: tc.ok, fontSize: fMicro),
                                ),
                              ] else if (s.notify &&
                                  run.status != RunbookRunStatus.running) ...[
                                const SizedBox(width: 8),
                                Text(
                                  UiText.t('未通知', 'Not notified'),
                                  style: TextStyle(
                                      color: tc.textMuted,
                                      fontSize: fMicro),
                                ),
                              ],
                            ],
                          ),
                          if ((run.resultSummary ?? '').isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: SelectableText(
                                run.resultSummary!,
                                maxLines: 6,
                                style: TextStyle(
                                    color: tc.textMuted, fontSize: fMicro),
                              ),
                            ),
                          if ((run.error ?? '').isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: SelectableText(
                                run.error!,
                                maxLines: 4,
                                style: TextStyle(
                                    color: tc.error, fontSize: fMicro),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(UiText.t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(UiText.t('定时 Runbook', 'Scheduled runbooks')),
        actions: [
          IconButton(
            tooltip: UiText.t('新建', 'New'),
            icon: const Icon(Icons.add),
            onPressed: () => _edit(),
          ),
          IconButton(
            tooltip: UiText.t('刷新', 'Refresh'),
            icon: const Icon(Icons.refresh),
            onPressed: _load,
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: Column(
            children: [
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(pStandard, pSmall, pStandard, 0),
                padding: const EdgeInsets.all(pSmall),
                decoration: BoxDecoration(
                  color: tc.warnBg,
                  borderRadius: BorderRadius.circular(rSmall),
                  border: Border.all(color: tc.warnLine),
                ),
                child: Text(
                  UiText.t(
                    '调度仅在 App 运行期间生效（桌面端优先）。需要长期无人值守请保持应用运行；'
                    '读类命令自动执行，写类命令默认等待审批。',
                    'Schedules run while the app is open (desktop first). Keep it running for unattended jobs. '
                    'Read-only commands run automatically; write commands wait for approval by default.',
                  ),
                  style: TextStyle(color: tc.textSub, fontSize: fMicro),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _schedules.isEmpty
                        ? _buildEmpty(tc)
                        : RefreshIndicator(
                            onRefresh: _load,
                            child: ListView.separated(
                              padding: const EdgeInsets.all(pStandard),
                              itemCount: _schedules.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: pSmall),
                              itemBuilder: (_, index) =>
                                  _buildCard(tc, _schedules[index]),
                            ),
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmpty(ThemeColors tc) {
    return ListView(
      padding: const EdgeInsets.all(pStandard),
      children: [
        const SizedBox(height: 100),
        Icon(Icons.schedule_outlined, size: 36, color: tc.textMuted),
        const SizedBox(height: 10),
        Text(
          UiText.t('还没有定时任务', 'No schedules yet'),
          textAlign: TextAlign.center,
          style: TextStyle(
              color: tc.textMain, fontSize: fBody, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Text(
          UiText.t('把巡检/备份/证书检查用的 Runbook 配成定时任务，结果会写入历史并可按通知配置推送。',
              'Schedule inspection/backup/certificate runbooks; results are stored and can be pushed via webhook.'),
          textAlign: TextAlign.center,
          style: TextStyle(color: tc.textSub, fontSize: fSmall),
        ),
        const SizedBox(height: 12),
        Center(
          child: FilledButton.icon(
            onPressed: () => _edit(),
            icon: const Icon(Icons.add, size: 16),
            label: Text(UiText.t('新建定时任务', 'New schedule')),
          ),
        ),
      ],
    );
  }

  Widget _buildCard(ThemeColors tc, RunbookSchedule s) {
    final busy = _busy.contains(s.id);
    final runbook = RunbooksDao.getCachedById(s.runbookId);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        // v4：计划卡是列表数据卡，s1 底 + rCard + 1px line，无阴影。
        color: tc.card,
        borderRadius: BorderRadius.circular(rCard),
        border: Border.all(color: tc.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.event_repeat, size: 16, color: tc.run),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  runbook?.name ?? UiText.t('（Runbook 已删除）', '(runbook deleted)'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: tc.textMain,
                      fontSize: fBody,
                      fontWeight: FontWeight.w600),
                ),
              ),
              InstrumentSwitch(
                value: s.enabled,
                onChanged: busy ? null : (v) => _toggle(s, v),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            [
              s.usesCron
                  ? describeCron(s.cron!)
                  : s.frequencyLabel,
              '${UiText.t('权限', 'mode')}=${s.permissionMode.name}',
              '${UiText.t('主机', 'hosts')}=${s.hostIds.isEmpty ? '—' : s.hostIds.join(',')}',
              '${UiText.t('通知', 'notify')}=${s.notify ? 'on' : 'off'}',
              '${UiText.t('补跑', 'catch-up')}=${s.catchUp ? 'on' : 'off'}',
            ].join(' · '),
            style: TextStyle(color: tc.textSub, fontSize: fMicro),
          ),
          const SizedBox(height: 2),
          Text(
            '${UiText.t('下次', 'next')}: ${_formatTime(s.nextRunAt)}'
            ' · ${UiText.t('上次', 'last')}: ${_formatTime(s.lastRunAt)}',
            style: TextStyle(
              color: tc.textMuted,
              fontSize: fMicro,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (busy)
                const Padding(
                  padding: EdgeInsets.only(right: 8),
                  child: SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.5),
                  ),
                ),
              TextButton(
                onPressed: busy ? null : () => _runNow(s),
                child: Text(UiText.t('立即运行', 'Run now'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
              TextButton(
                onPressed: () => _showHistory(s),
                child: Text(UiText.t('历史', 'History'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
              TextButton(
                onPressed: busy ? null : () => _edit(s),
                child: Text(UiText.t('编辑', 'Edit'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
              TextButton(
                onPressed: busy ? null : () => _delete(s),
                child: Text(UiText.t('删除', 'Delete'),
                    style: TextStyle(fontSize: fMicro, color: tc.error)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 新建/编辑定时任务对话框
class _ScheduleEditorDialog extends ConsumerStatefulWidget {
  const _ScheduleEditorDialog({this.schedule});

  final RunbookSchedule? schedule;

  @override
  ConsumerState<_ScheduleEditorDialog> createState() =>
      _ScheduleEditorDialogState();
}

class _ScheduleEditorDialogState extends ConsumerState<_ScheduleEditorDialog> {
  String? _runbookId;
  final Set<String> _hostIds = {};
  bool _useCron = false;
  late final TextEditingController _intervalCtrl;
  late final TextEditingController _cronCtrl;
  AgentPermissionMode _permissionMode = AgentPermissionMode.ask;
  bool _notify = true;
  bool _catchUp = true;
  final Map<String, TextEditingController> _variableCtrls = {};

  @override
  void initState() {
    super.initState();
    final s = widget.schedule;
    _runbookId = s?.runbookId;
    _hostIds.addAll(s?.hostIds ?? const []);
    _useCron = s?.usesCron ?? false;
    _intervalCtrl = TextEditingController(
        text: s?.intervalSeconds == null
            ? '60'
            : '${(s!.intervalSeconds! ~/ 60).clamp(1, 100000)}');
    _cronCtrl = TextEditingController(text: s?.cron ?? '0 * * * *');
    _permissionMode = s?.permissionMode ?? AgentPermissionMode.ask;
    _notify = s?.notify ?? true;
    _catchUp = s?.catchUp ?? true;
    _syncVariableControllers(s?.variables ?? const <String, String>{});
  }

  void _syncVariableControllers(Map<String, String> values) {
    final runbook = _runbookId == null
        ? null
        : RunbooksDao.getCachedById(_runbookId!);
    final vars = runbook?.getAllVariables() ?? const <String>[];
    for (final v in vars) {
      _variableCtrls.putIfAbsent(
          v, () => TextEditingController(text: values[v] ?? ''));
    }
    final stale = _variableCtrls.keys.where((k) => !vars.contains(k)).toList();
    for (final k in stale) {
      _variableCtrls.remove(k)?.dispose();
    }
  }

  @override
  void dispose() {
    _intervalCtrl.dispose();
    _cronCtrl.dispose();
    for (final c in _variableCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final tc = ThemeColors.of(context);
    void error(String msg) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg), backgroundColor: tc.error),
      );
    }

    if (_runbookId == null || _runbookId!.isEmpty) {
      error(UiText.t('请选择一个 Runbook', 'Select a runbook'));
      return;
    }
    if (_hostIds.isEmpty) {
      error(UiText.t('至少选择一台主机', 'Select at least one host'));
      return;
    }
    int? intervalSeconds;
    String? cron;
    if (_useCron) {
      cron = _cronCtrl.text.trim();
      final err = RunbookScheduler.validateCron(cron);
      if (err != null) {
        error('${UiText.t('cron 无效', 'Invalid cron')}: $err');
        return;
      }
    } else {
      final minutes = int.tryParse(_intervalCtrl.text.trim());
      if (minutes == null || minutes <= 0) {
        error(UiText.t('间隔必须是正整数分钟', 'Interval must be a positive number of minutes'));
        return;
      }
      intervalSeconds = minutes * 60;
    }

    final variables = <String, String>{
      for (final e in _variableCtrls.entries)
        if (e.value.text.trim().isNotEmpty) e.key: e.value.text.trim(),
    };
    final runbook = RunbooksDao.getCachedById(_runbookId!);
    final missing = runbook == null
        ? const <String>[]
        : runbook
            .getAllVariables()
            .where((v) => (variables[v] ?? '').isEmpty)
            .toList();
    if (missing.isNotEmpty) {
      error('${UiText.t('变量未填写', 'Missing variables')}: '
          '${missing.map((v) => '{{$v}}').join('、')}');
      return;
    }

    final now = DateTime.now();
    final existing = widget.schedule;
    final schedule = RunbookSchedule(
      id: existing?.id ?? _uuid.v4(),
      runbookId: _runbookId!,
      hostIds: _hostIds.toList(),
      cron: _useCron ? cron : null,
      intervalSeconds: _useCron ? null : intervalSeconds,
      permissionMode: _permissionMode,
      enabled: existing?.enabled ?? true,
      notify: _notify,
      catchUp: _catchUp,
      variables: variables,
      lastRunAt: existing?.lastRunAt,
      nextRunAt: RunbookScheduler.computeNextRun(
        RunbookSchedule(
          id: existing?.id ?? '',
          runbookId: _runbookId!,
          createdAt: existing?.createdAt ?? now,
          intervalSeconds: _useCron ? null : intervalSeconds,
          cron: _useCron ? cron : null,
          hostIds: _hostIds.toList(),
        ),
        now,
      ),
      createdAt: existing?.createdAt ?? now,
    );
    await RunbookSchedulesDao.upsert(schedule);
    if (!mounted) return;
    Navigator.of(context).pop(schedule);
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final runbooks = ref.watch(runbooksProvider);
    final hosts =
        ref.watch(hostsProvider).valueOrNull ?? const <HostConfig>[];
    final inputStyle = TextStyle(color: tc.textMain, fontSize: fSmall);
    return AlertDialog(
      title: Text(
        widget.schedule == null
            ? UiText.t('新建定时任务', 'New schedule')
            : UiText.t('编辑定时任务', 'Edit schedule'),
        style: TextStyle(color: tc.textMain, fontSize: fBody),
      ),
      content: SizedBox(
        width: 640,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: _runbookId,
                decoration: InputDecoration(
                  labelText: UiText.t('Runbook', 'Runbook'),
                  isDense: true,
                ),
                dropdownColor: tc.cardElevated,
                style: inputStyle,
                items: runbooks
                    .map((r) => DropdownMenuItem(
                          value: r.id,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 原 emoji 随 fSmall(12) 文字排布；图标取同档 14（图标
                              // 在 12–13 字号下偏小），色 textSub 不抢名称。
                              RunbookIcon(
                                  icon: r.icon, size: 14, color: tc.textSub),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(r.name,
                                    overflow: TextOverflow.ellipsis),
                              ),
                            ],
                          ),
                        ))
                    .toList(),
                onChanged: (v) {
                  setState(() {
                    _runbookId = v;
                    _syncVariableControllers(const <String, String>{});
                  });
                },
              ),
              const SizedBox(height: pSmall),
              Text(UiText.t('目标主机', 'Target hosts'),
                  style: TextStyle(color: tc.textSub, fontSize: fMicro)),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _hostChip('local', UiText.t('本机', 'Local')),
                  for (final HostConfig h in hosts)
                    _hostChip(h.id, h.name),
                ],
              ),
              const SizedBox(height: pSmall),
              DropdownButtonFormField<bool>(
                initialValue: _useCron,
                decoration: InputDecoration(
                  labelText: UiText.t('频率类型', 'Frequency'),
                  isDense: true,
                ),
                dropdownColor: tc.cardElevated,
                style: inputStyle,
                items: [
                  DropdownMenuItem(
                      value: false,
                      child: Text(UiText.t('固定间隔', 'Interval'))),
                  DropdownMenuItem(
                      value: true, child: Text(UiText.t('cron 表达式', 'Cron'))),
                ],
                onChanged: (v) => setState(() => _useCron = v == true),
              ),
              const SizedBox(height: pSmall),
              if (_useCron)
                TextField(
                  controller: _cronCtrl,
                  style: inputStyle.copyWith(
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontFeatures: kTabularFigures,
                  ),
                  decoration: InputDecoration(
                    labelText: UiText.t('cron（分 时 日 月 周）', 'cron (min hour dom mon dow)'),
                    helperText: UiText.t('例：0 3 * * * 每天 03:00；*/30 * * * * 每 30 分钟',
                        'e.g. 0 3 * * * daily 03:00; */30 * * * * every 30 min'),
                    isDense: true,
                  ),
                )
              else
                TextField(
                  controller: _intervalCtrl,
                  keyboardType: TextInputType.number,
                  style: inputStyle,
                  decoration: InputDecoration(
                    labelText: UiText.t('间隔（分钟）', 'Interval (minutes)'),
                    isDense: true,
                  ),
                ),
              const SizedBox(height: pSmall),
              DropdownButtonFormField<AgentPermissionMode>(
                initialValue: _permissionMode,
                decoration: InputDecoration(
                  labelText: UiText.t('执行权限', 'Permission mode'),
                  isDense: true,
                ),
                dropdownColor: tc.cardElevated,
                style: inputStyle,
                items: AgentPermissionMode.values
                    .map((m) => DropdownMenuItem(
                          value: m,
                          child: Text(switch (m) {
                            AgentPermissionMode.readOnly =>
                              UiText.t('只读', 'Read-only'),
                            AgentPermissionMode.ask =>
                              UiText.t('写入前询问（推荐）', 'Ask before writes'),
                            AgentPermissionMode.auto =>
                              UiText.t('自动执行', 'Auto'),
                            AgentPermissionMode.fullAuto =>
                              UiText.t('全自动（高风险）', 'Full auto (risky)'),
                          }),
                        ))
                    .toList(),
                onChanged: (v) =>
                    setState(() => _permissionMode = v ?? AgentPermissionMode.ask),
              ),
              if (_permissionMode == AgentPermissionMode.fullAuto)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    UiText.t(
                      '⚠ 全自动：写类命令将不经审批直接执行。仅在你完全信任该 Runbook 时使用。',
                      '⚠ Full auto: write commands run without approval. Only use for runbooks you fully trust.',
                    ),
                    style: TextStyle(color: tc.warn, fontSize: fMicro),
                  ),
                ),
              const SizedBox(height: pSmall),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _notify,
                title: Text(UiText.t('结果通知', 'Notify result'),
                    style: TextStyle(color: tc.textMain, fontSize: fSmall)),
                subtitle: Text(
                    UiText.t('通过已配置的 webhook 推送执行结果',
                        'Push results through the configured webhook'),
                    style: TextStyle(color: tc.textSub, fontSize: fMicro)),
                onChanged: (v) => setState(() => _notify = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _catchUp,
                title: Text(UiText.t('错过补跑', 'Catch up missed runs'),
                    style: TextStyle(color: tc.textMain, fontSize: fSmall)),
                subtitle: Text(
                    UiText.t('App 未运行错过执行时，启动后补跑一次；关闭则跳过并留痕',
                        'Run once after startup if a slot was missed; otherwise skip and record'),
                    style: TextStyle(color: tc.textSub, fontSize: fMicro)),
                onChanged: (v) => setState(() => _catchUp = v),
              ),
              if (_variableCtrls.isNotEmpty) ...[
                const SizedBox(height: pSmall),
                Text(UiText.t('变量', 'Variables'),
                    style: TextStyle(color: tc.textSub, fontSize: fMicro)),
                for (final e in _variableCtrls.entries)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: TextField(
                      controller: e.value,
                      style: inputStyle,
                      decoration: InputDecoration(
                        labelText: '{{${e.key}}}',
                        isDense: true,
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(UiText.t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _save,
          child: Text(UiText.t('保存', 'Save')),
        ),
      ],
    );
  }

  Widget _hostChip(String id, String name) {
    final selected = _hostIds.contains(id);
    return FilterChip(
      label: Text(name, style: const TextStyle(fontSize: fMicro)),
      selected: selected,
      onSelected: (v) {
        setState(() {
          if (v) {
            _hostIds.add(id);
          } else {
            _hostIds.remove(id);
          }
        });
      },
    );
  }
}
