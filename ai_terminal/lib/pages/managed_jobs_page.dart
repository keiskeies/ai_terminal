import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/managed_job.dart';
import '../providers/terminal_provider.dart' as tp;
import '../services/command_executor.dart';
import '../services/daos.dart';
import '../services/managed_job_service.dart';
import '../widgets/instrument.dart';

/// 托管后台作业页（WP5）
///
/// 展示作业状态/退出码/耗时，支持刷新、看尾部日志、取消。
/// 复用已连接的终端会话（不另建连接路径）；作业本身在远端独立运行，
/// 页面只负责观测与取消。
class ManagedJobsPage extends ConsumerStatefulWidget {
  const ManagedJobsPage({super.key});

  @override
  ConsumerState<ManagedJobsPage> createState() => _ManagedJobsPageState();
}

class _ManagedJobsPageState extends ConsumerState<ManagedJobsPage> {
  List<ManagedJob> _jobs = [];
  bool _loading = true;
  final Set<String> _busy = {};
  Timer? _autoRefresh;

  @override
  void initState() {
    super.initState();
    _load().then((_) => _scheduleAutoRefresh());
  }

  @override
  void dispose() {
    _autoRefresh?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final jobs = await ManagedJobsDao.getAll(limit: 100);
      if (!mounted) return;
      setState(() {
        _jobs = jobs;
        _loading = false;
      });
      _scheduleAutoRefresh();
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  /// 有运行中的作业时每 5 秒静默刷新一次状态
  void _scheduleAutoRefresh() {
    _autoRefresh?.cancel();
    if (!_jobs.any((j) => j.isActive)) return;
    _autoRefresh = Timer.periodic(const Duration(seconds: 5), (_) {
      _refreshActive(silent: true);
    });
  }

  ({CommandExecutor executor, bool isLocal})? _executorFor(String hostId) {
    final tabs = ref.read(tp.terminalProvider).tabs;
    for (final tab in tabs) {
      if (!tab.isConnected) continue;
      if (hostId == 'local' && tab.isLocal) {
        final exec = tab.localService;
        if (exec != null && exec.isConnected) {
          return (executor: exec, isLocal: true);
        }
      }
      if (tab.hostId == hostId && !tab.isLocal) {
        final exec = tab.service;
        if (exec != null && exec.isConnected) {
          return (executor: exec, isLocal: false);
        }
      }
    }
    return null;
  }

  Future<void> _refreshActive({bool silent = false}) async {
    final active = _jobs.where((j) => j.isActive).toList();
    if (active.isEmpty) return;
    final service = ManagedJobService();
    var changed = false;
    for (final job in active) {
      final conn = _executorFor(job.hostId);
      if (conn == null) continue;
      try {
        await service.refresh(job, executor: conn.executor);
        changed = true;
      } catch (_) {
        // 单台失败不影响其他作业
      }
    }
    if (!changed) return;
    final latest = await ManagedJobsDao.getAll(limit: 100);
    if (!mounted) return;
    setState(() => _jobs = latest);
    if (!silent) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(UiText.t('已刷新作业状态', 'Job status refreshed')),
        duration: const Duration(seconds: 1),
      ));
    }
    _scheduleAutoRefresh();
  }

  Future<void> _refreshOne(ManagedJob job) async {
    final conn = _executorFor(job.hostId);
    if (conn == null) {
      _toast(UiText.t(
          '主机未连接：请先打开该主机终端', 'Host is not connected: open its terminal first'));
      return;
    }
    setState(() => _busy.add(job.id));
    try {
      await ManagedJobService().refresh(job, executor: conn.executor);
      await _load();
    } catch (e) {
      _toast(UiText.form('刷新失败: {e}', 'Refresh failed: {e}', {'e': e}));
    } finally {
      if (mounted) setState(() => _busy.remove(job.id));
    }
  }

  Future<void> _showLogs(ManagedJob job) async {
    final conn = _executorFor(job.hostId);
    if (conn == null) {
      _toast(UiText.t(
          '主机未连接：请先打开该主机终端', 'Host is not connected: open its terminal first'));
      return;
    }
    setState(() => _busy.add(job.id));
    try {
      final latest = await ManagedJobService()
          .refresh(job, executor: conn.executor);
      final logs = await ManagedJobService()
          .logs(latest, executor: conn.executor, tail: 300);
      await _load();
      if (!mounted) return;
      final tc = ThemeColors.of(context);
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: tc.cardElevated,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rCard),
            side: BorderSide(color: tc.border),
          ),
          title: Text(
            '${UiText.t('作业日志', 'Job logs')} · ${latest.id}',
            style: TextStyle(
              color: tc.textMain,
              fontSize: fBody,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              fontFeatures: kTabularFigures,
            ),
          ),
          content: SizedBox(
            width: 720,
            height: 460,
            child: SingleChildScrollView(
              child: SelectableText(
                logs.trim().isEmpty
                    ? UiText.t('（暂无日志输出）', '(no output yet)')
                    : logs,
                style: TextStyle(
                  color: tc.textBody,
                  fontSize: fMono,
                  height: 1.4,
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontFeatures: kTabularFigures,
                ),
              ),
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
    } catch (e) {
      _toast(UiText.form('读取日志失败: {e}', 'Failed to read logs: {e}', {'e': e}));
    } finally {
      if (mounted) setState(() => _busy.remove(job.id));
    }
  }

  Future<void> _cancel(ManagedJob job) async {
    final tc = ThemeColors.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rCard),
          side: BorderSide(color: tc.border),
        ),
        title: Text(UiText.t('取消作业', 'Cancel job'),
            style: TextStyle(color: tc.textMain, fontSize: fBody)),
        content: Text(
          UiText.form('将终止 {id}（pid={v2}）及其子进程，已产生的部分结果不会回滚。继续？', 'This terminates {id} (pid={v2}) and its children. Partial results are not rolled back. Continue?', {'id': job.id, 'v2': job.pid ?? '?'}),
          style: TextStyle(color: tc.textSub, fontSize: fSmall),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(UiText.t('返回', 'Back')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: tc.error,
              foregroundColor: tc.onAccent,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(UiText.t('终止作业', 'Terminate')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final conn = _executorFor(job.hostId);
    if (conn == null) {
      _toast(UiText.t(
          '主机未连接：无法取消作业', 'Host is not connected: cannot cancel'));
      return;
    }
    setState(() => _busy.add(job.id));
    try {
      await ManagedJobService().cancel(job, executor: conn.executor);
      await _load();
      _toast(UiText.t('作业已取消', 'Job cancelled'));
    } on ManagedJobException catch (e) {
      _toast(e.message);
    } catch (e) {
      _toast(UiText.form('取消失败: {e}', 'Cancel failed: {e}', {'e': e}));
    } finally {
      if (mounted) setState(() => _busy.remove(job.id));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  /// v4 语义：运行/启动=run 蓝、已完成=ok 绿、失败/丢失=error 红、已取消=warn 琥珀。
  InstrumentState _statusState(ManagedJobStatus status) {
    switch (status) {
      case ManagedJobStatus.starting:
      case ManagedJobStatus.running:
        return InstrumentState.running;
      case ManagedJobStatus.exited:
        return InstrumentState.done;
      case ManagedJobStatus.failed:
      case ManagedJobStatus.lost:
        return InstrumentState.blocked;
      case ManagedJobStatus.cancelled:
        return InstrumentState.waiting;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(UiText.t('托管作业', 'Managed jobs')),
        actions: [
          IconButton(
            tooltip: UiText.t('刷新', 'Refresh'),
            icon: const Icon(Icons.refresh),
            onPressed: _refreshActive,
          ),
        ],
      ),
      // v4 §5：一级页大面积底铺仪表网格。
      body: GridBackground(
        major: true,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _jobs.isEmpty
                    ? _buildEmpty(tc)
                    : RefreshIndicator(
                        onRefresh: _refreshActive,
                        child: ListView.separated(
                          padding: const EdgeInsets.all(pStandard),
                          itemCount: _jobs.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: pSmall),
                          itemBuilder: (context, index) =>
                              _buildCard(tc, _jobs[index]),
                        ),
                      ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmpty(ThemeColors tc) {
    return ListView(
      padding: const EdgeInsets.all(pStandard),
      children: [
        const SizedBox(height: 120),
        Icon(Icons.work_outline, size: 36, color: tc.textMuted),
        const SizedBox(height: 10),
        Text(
          UiText.t('还没有托管作业', 'No managed jobs yet'),
          textAlign: TextAlign.center,
          style: TextStyle(
              color: tc.textMain, fontSize: fBody, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Text(
          UiText.t(
            '让 Agent 用 job_start 启动备份/构建等长任务；作业会独立运行并在列表中显示退出码。',
            'Ask the agent to use job_start for long tasks (backup/build). Jobs run independently and show their exit code here.',
          ),
          textAlign: TextAlign.center,
          style: TextStyle(color: tc.textSub, fontSize: fSmall),
        ),
        const SizedBox(height: 12),
        Center(
          child: OutlinedButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh, size: 14),
            label: Text(UiText.t('重新加载', 'Reload')),
          ),
        ),
      ],
    );
  }

  Widget _buildCard(ThemeColors tc, ManagedJob job) {
    final state = _statusState(job.status);
    final busy = _busy.contains(job.id);
    final dur = job.duration;
    final durationText = dur == null
        ? ''
        : dur.inMinutes > 0
            ? '${dur.inMinutes}m ${dur.inSeconds % 60}s'
            : '${dur.inSeconds}s';
    return Container(
      padding: const EdgeInsets.all(pCompact),
      decoration: BoxDecoration(
        color: tc.card,
        borderRadius: BorderRadius.circular(rCard),
        border: Border.all(color: tc.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                job.isActive ? Icons.hourglass_top : Icons.task_alt,
                size: 15,
                color: switch (state) {
                  InstrumentState.running => tc.run,
                  InstrumentState.done => tc.ok,
                  InstrumentState.blocked => tc.error,
                  InstrumentState.waiting => tc.warn,
                  _ => tc.textSub,
                },
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  job.description.isEmpty ? job.id : job.description,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: tc.textMain,
                    fontSize: fBody,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              StatusBadge(
                state: state,
                label: job.statusLabel,
                dense: true,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              job.id,
              'host=${job.hostId}',
              if (job.pid != null) 'pid=${job.pid}',
              if (job.exitCode != null) 'exit=${job.exitCode}',
              if (durationText.isNotEmpty) durationText,
              job.platform,
            ].join(' · '),
            style: TextStyle(
              color: tc.textSub,
              fontSize: fMicro,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            job.command.replaceAll(RegExp(r'\s+'), ' '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tc.textMuted,
              fontSize: fMicro,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 6),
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
                onPressed: busy ? null : () => _showLogs(job),
                child: Text(UiText.t('日志', 'Logs'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
              TextButton(
                onPressed: busy ? null : () => _refreshOne(job),
                child: Text(UiText.t('刷新', 'Refresh'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
              if (job.isActive)
                TextButton(
                  onPressed: busy ? null : () => _cancel(job),
                  child: Text(
                    UiText.t('取消', 'Cancel'),
                    style: TextStyle(fontSize: fMicro, color: tc.error),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
