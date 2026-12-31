import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/host_profile.dart';
import '../providers/terminal_provider.dart' as tp;
import '../services/command_executor.dart';
import '../services/daos.dart';
import '../services/host_profile_service.dart';
import '../widgets/instrument.dart';

/// 主机画像页（WP3）
///
/// 展示缓存画像与基线信息；刷新只复用已连接终端会话，
/// 避免在设置页另建一套凭据/连接路径（R7）。
class HostProfilesPage extends ConsumerStatefulWidget {
  const HostProfilesPage({super.key});

  @override
  ConsumerState<HostProfilesPage> createState() => _HostProfilesPageState();
}

class _HostProfilesPageState extends ConsumerState<HostProfilesPage> {
  List<HostProfile> _profiles = [];
  bool _loading = true;
  final Set<String> _refreshing = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final profiles = await HostProfilesDao.getAll();
      if (!mounted) return;
      setState(() {
        _profiles = profiles;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  /// 找到该主机的活动终端会话（本地会话用 local）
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

  Future<void> _refresh(HostProfile profile) async {
    final conn = _executorFor(profile.hostId);
    if (conn == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(UiText.t(
          '请先连接该主机后再刷新画像',
          'Connect to this host before refreshing its profile',
        )),
      ));
      return;
    }
    setState(() => _refreshing.add(profile.hostId));
    try {
      await HostProfileService().collect(
        hostId: profile.hostId,
        executor: conn.executor,
        isLocal: conn.isLocal,
      );
      await _load();
    } finally {
      if (mounted) setState(() => _refreshing.remove(profile.hostId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(UiText.t('主机画像', 'Host profiles'))),
      // v4 §5：一级页大面积底铺仪表网格。
      body: GridBackground(
        major: true,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _profiles.isEmpty
                    ? _buildEmpty(tc)
                    : ListView.separated(
                        padding: const EdgeInsets.all(pStandard),
                        itemCount: _profiles.length,
                        separatorBuilder: (_, __) =>
                            const SizedBox(height: pSmall),
                        itemBuilder: (context, index) =>
                            _buildCard(tc, _profiles[index]),
                      ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmpty(ThemeColors tc) {
    return Padding(
      padding: const EdgeInsets.all(pStandard),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.dns_outlined, size: 36, color: tc.textMuted),
          const SizedBox(height: 10),
          Text(
            UiText.t('还没有主机画像', 'No host profiles yet'),
            style: TextStyle(
                color: tc.textMain, fontSize: fBody, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            UiText.t(
              '让 Agent 连接主机后调用 host_profile 工具，或连接主机后在这里刷新。',
              'Ask the agent to call host_profile after connecting, or connect the host and refresh here.',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh, size: 14),
            label: Text(UiText.t('重新加载', 'Reload')),
          ),
        ],
      ),
    );
  }

  Widget _buildCard(ThemeColors tc, HostProfile p) {
    final stale = p.isStale();
    final refreshing = _refreshing.contains(p.hostId);
    final running = p.services.where((s) => s.active).length;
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
              Icon(Icons.dns_outlined, size: 15, color: tc.run),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  p.hostname.isEmpty ? p.hostId : '${p.hostname}（${p.hostId}）',
                  style: TextStyle(
                    color: tc.textMain,
                    fontSize: fBody,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (stale)
                StatusBadge(
                  state: InstrumentState.waiting,
                  label: UiText.t('已过期', 'Stale'),
                  dense: true,
                ),
              const SizedBox(width: 6),
              TextButton.icon(
                onPressed: refreshing ? null : () => _refresh(p),
                icon: refreshing
                    ? const SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(strokeWidth: 1.5),
                      )
                    : const Icon(Icons.refresh, size: 13),
                label: Text(UiText.t('刷新', 'Refresh'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              if (p.os.isNotEmpty) p.os,
              if (p.initSystem.isNotEmpty) 'init=${p.initSystem}',
              if (p.packageManager.isNotEmpty) p.packageManager,
              '${UiText.t('服务', 'services')} $running/${p.services.length}',
              '${UiText.t('端口', 'ports')} ${p.ports.length}',
            ].join(' · '),
            style: TextStyle(
              color: tc.textSub,
              fontSize: fSmall,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (p.ports.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '${UiText.t('监听', 'listening')}: '
              '${(p.ports.toList()..sort()).take(16).join(', ')}'
              '${p.ports.length > 16 ? ' …' : ''}',
              style: TextStyle(
                color: tc.textMuted,
                fontSize: fMicro,
                fontFamily: kMonoFontFamily,
                fontFamilyFallback: kMonoFontFallback,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${UiText.t('采集于', 'Collected')} ${p.collectedAt.toIso8601String()}'
                  '${p.baselineHash.isEmpty ? '' : ' · ${p.baselineHash}'}',
                  style: TextStyle(
                      color: tc.textMuted,
                      fontSize: fMicro,
                      fontFamily: kMonoFontFamily,
                      fontFamilyFallback: kMonoFontFallback,
                      fontFeatures: kTabularFigures),
                ),
              ),
              // 主机详情直接展开该主机的记忆，省去在记忆页再选一次主机
              TextButton(
                onPressed: () =>
                    context.push('/host-memory?hostId=${p.hostId}'),
                child: Text(UiText.t('记忆', 'Memory'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
              TextButton(
                onPressed: () => _showDetail(p),
                child: Text(UiText.t('查看详情', 'Details'),
                    style: const TextStyle(fontSize: fMicro)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _showDetail(HostProfile p) {
    final tc = ThemeColors.of(context);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rCard),
          side: BorderSide(color: tc.border),
        ),
        title: Text(p.hostname.isEmpty ? p.hostId : p.hostname),
        content: SizedBox(
          width: 640,
          child: SingleChildScrollView(
            child: SelectableText(
              const HostProfileFormatter().format(p),
              style: TextStyle(
                color: tc.textBody,
                fontSize: fSmall,
                height: 1.45,
                fontFamily: kMonoFontFamily,
                fontFamilyFallback: kMonoFontFallback,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => _showChangeHistory(p),
            child: Text(UiText.t('变更历史', 'Change history')),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(UiText.t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  /// WP3：主机画像旁的“变更历史”入口，读本地变更台账（最近 50 条）。
  Future<void> _showChangeHistory(HostProfile p) async {
    final tc = ThemeColors.of(context);
    final records = await ChangeRecordsDao.getByHost(p.hostId, limit: 50);
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rCard),
          side: BorderSide(color: tc.border),
        ),
        title: Text(UiText.form('变更历史 · {hostId}', 'Change history · {hostId}', {'hostId': p.hostId})),
        content: SizedBox(
          width: 720,
          height: 420,
          child: records.isEmpty
              ? Center(
                  child: Text(
                    UiText.t('暂无变更记录', 'No change records yet'),
                    style: TextStyle(color: tc.textSub, fontSize: fSmall),
                  ),
                )
              : ListView.separated(
                  itemCount: records.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, color: tc.border),
                  itemBuilder: (_, i) {
                    final r = records[i];
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        r.isRollbackable
                            ? Icons.restore
                            : Icons.check_circle_outline,
                        size: 16,
                        color: r.isRollbackable ? tc.ok : tc.textSub,
                      ),
                      title: Text(
                        r.command,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tc.textBody,
                          fontSize: fSmall,
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      subtitle: Text(
                        '${r.timestamp.toString().substring(0, 19)} · ${r.type.name}',
                        style: TextStyle(
                            color: tc.textSub,
                            fontSize: fMicro,
                            fontFamily: kMonoFontFamily,
                            fontFamilyFallback: kMonoFontFallback,
                            fontFeatures: kTabularFigures),
                      ),
                      trailing: r.isRollbackable
                          ? Tooltip(
                              message: r.rollbackDescription ??
                                  r.rollbackCommand ??
                                  '',
                              child: Icon(Icons.undo,
                                  size: 14, color: tc.textSub),
                            )
                          : null,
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
}

/// 画像文本化（与 Agent 工具输出保持同一份结构）
class HostProfileFormatter {
  const HostProfileFormatter();

  String format(HostProfile p) {
    final buf = StringBuffer();
    buf.writeln('hostId: ${p.hostId}');
    buf.writeln('collectedAt: ${p.collectedAt.toIso8601String()}');
    buf.writeln('os: ${p.os}');
    buf.writeln('kernel: ${p.kernel}');
    buf.writeln('init: ${p.initSystem}');
    buf.writeln('packageManager: ${p.packageManager}');
    buf.writeln('shell: ${p.shell}');
    buf.writeln('hostname: ${p.hostname}');
    buf.writeln('timezone: ${p.timezone}');
    buf.writeln('baseline: ${p.baselineHash}');
    if (p.services.isNotEmpty) {
      buf.writeln('\nservices:');
      for (final s in p.services) {
        buf.writeln('  ${s.name} active=${s.active} enabled=${s.enabled}');
      }
    }
    if (p.ports.isNotEmpty) {
      buf.writeln('\nports: ${(p.ports.toList()..sort()).join(', ')}');
    }
    if (p.cronEntries.isNotEmpty) {
      buf.writeln('\ncron:');
      for (final c in p.cronEntries) {
        buf.writeln('  $c');
      }
    }
    if (p.timers.isNotEmpty) {
      buf.writeln('\ntimers: ${p.timers.join(', ')}');
    }
    if (p.certificates.isNotEmpty) {
      buf.writeln('\ncertificates:');
      for (final c in p.certificates) {
        buf.writeln(
            '  ${c.path} expires=${c.expiresAt?.toIso8601String() ?? '?'}');
      }
    }
    if (p.packages.isNotEmpty) {
      buf.writeln('\npackages (${p.packages.length}):');
      for (final pkg in p.packages.take(40)) {
        buf.writeln('  ${pkg.name} ${pkg.version}');
      }
    }
    return buf.toString();
  }
}
