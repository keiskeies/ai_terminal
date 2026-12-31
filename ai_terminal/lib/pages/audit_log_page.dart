import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../l10n/app_localizations.dart';
import '../utils/audit_logger.dart';
import '../services/daos.dart';
import '../core/ui_text.dart';
import '../services/mcp_tool_adapter.dart';
import '../providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/app_toast.dart';
import '../widgets/instrument.dart';

/// 搜索框高 34：v4 §5 搜索框口径；窄屏改走 InstrumentField 的 40 触控下限。
const double _kSearchFieldHeight = 34.0;

class AuditLogPage extends ConsumerStatefulWidget {
  final String? hostId;

  const AuditLogPage({super.key, this.hostId});

  @override
  ConsumerState<AuditLogPage> createState() => _AuditLogPageState();
}

class _AuditLogPageState extends ConsumerState<AuditLogPage> {
  List<Map<String, dynamic>> _logs = [];
  List<Map<String, dynamic>> _filteredLogs = [];
  bool _showOnlyBlocked = false;
  String? _filterHostId;
  String _searchQuery = '';
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _filterHostId = widget.hostId;
    _loadLogs();
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _loadLogs() {
    if (_filterHostId != null) {
      _logs = AuditLogger.getLogsForHost(_filterHostId!, limit: 200);
    } else {
      _logs = AuditLogger.getRecentLogs(limit: 200);
    }

    _applyFilter();
  }

  void _applyFilter() {
    var result = _logs;
    if (_showOnlyBlocked) {
      result = result.where((log) => log['safetyLevel'] == 'blocked').toList();
    }
    if (_searchQuery.isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      result = result.where((log) {
        final cmd = (log['command'] as String? ?? '').toLowerCase();
        final hostId = (log['hostId'] as String? ?? '').toLowerCase();
        final output = (log['output'] as String? ?? '').toLowerCase();
        return cmd.contains(q) || hostId.contains(q) || output.contains(q);
      }).toList();
    }
    _filteredLogs = result;
    setState(() {});
  }

  void _exportLogs() {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    if (_filteredLogs.isEmpty) {
      showTopSnackBar(
        context,
        SnackBar(
            content: Text(l10n.auditLogNoRecordsToCopy),
            behavior: SnackBarBehavior.floating),
      );
      return;
    }
    final buffer = StringBuffer();
    buffer.writeln(l10n.auditLogExportHeader);
    buffer.writeln(l10n.auditLogExportTime(DateTime.now().toIso8601String()));
    buffer.writeln(l10n.auditLogExportTotal(_filteredLogs.length));
    buffer.writeln('---');
    for (final log in _filteredLogs) {
      buffer.writeln(
          '[${log['timestamp']}] host=${log['hostId']} level=${log['safetyLevel']} executed=${log['executed']}');
      buffer.writeln('  cmd: ${log['command']}');
      if (log['output'] != null && (log['output'] as String).isNotEmpty) {
        buffer.writeln('  out: ${log['output']}');
      }
      buffer.writeln('');
    }
    final text = buffer.toString();
    Clipboard.setData(ClipboardData(text: text));
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(l10n.auditLogCopied(_filteredLogs.length)),
        backgroundColor: tc.ok,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  /// 安全等级 → 仪表状态（v4：ok=已验证安全 / warn=警告 / error=危险或拦截 / idle=未验证）。
  InstrumentState _safetyState(String level) {
    switch (level) {
      case 'safe':
        return InstrumentState.done;
      case 'warning':
        return InstrumentState.waiting;
      case 'danger':
      case 'blocked':
        return InstrumentState.blocked;
      default:
        return InstrumentState.untested;
    }
  }

  IconData _safetyIcon(String level) {
    switch (level) {
      case 'safe':
        return Icons.check_circle;
      case 'warning':
        return Icons.warning;
      case 'danger':
        return Icons.dangerous;
      case 'blocked':
        return Icons.block;
      default:
        return Icons.info;
    }
  }

  String _safetyLabel(String level) {
    final l10n = AppLocalizations.of(context)!;
    switch (level) {
      case 'safe':
        return l10n.auditLogSafetySafe;
      case 'warning':
        return l10n.auditLogSafetyWarning;
      case 'danger':
        return l10n.auditLogSafetyDanger;
      case 'blocked':
        return l10n.auditLogSafetyBlocked;
      case 'info':
        // MCP 外部工具调用记 info：既非本地命令危害，也不代表"已验证安全"
        return UiText.t('信息', 'Info');
      default:
        return level;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(
            _filterHostId != null ? l10n.auditLogTitle : l10n.auditLogAllTitle),
        actions: [
          IconButton(
            icon: const Icon(Icons.download, size: 20),
            tooltip: l10n.auditLogCopyTooltip,
            onPressed: _exportLogs,
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.filter_list, size: 20),
            onSelected: (value) {
              switch (value) {
                case 'all':
                  _showOnlyBlocked = false;
                  _filterHostId = null;
                  break;
                case 'blocked':
                  _showOnlyBlocked = true;
                  break;
                case 'thisHost':
                  _filterHostId = widget.hostId;
                  _showOnlyBlocked = false;
                  break;
              }
              _loadLogs();
            },
            itemBuilder: (ctx) => [
              PopupMenuItem(value: 'all', child: Text(l10n.auditLogFilterAll)),
              PopupMenuItem(
                  value: 'blocked', child: Text(l10n.auditLogFilterBlocked)),
              if (widget.hostId != null)
                PopupMenuItem(
                    value: 'thisHost',
                    child: Text(l10n.auditLogFilterThisHost)),
            ],
          ),
        ],
      ),
      body: GridBackground(
        major: true,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              children: [
              // 裁剪前告知（§9.2）：保留期裁剪会先导出再删，但用户有权知道
              // "旧记录已被导出到哪"。不提示等于换了地方悄悄搬走他的证据。
              if (AuditLogsDao.exportNoticePending &&
                  (AuditLogsDao.lastExportPath?.isNotEmpty ?? false))
                Padding(
                  padding: const EdgeInsets.fromLTRB(pStandard, 8, pStandard, 0),
                  child: Row(
                    children: [
                      Icon(Icons.archive_outlined, size: 13, color: tc.textSub),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          UiText.form('超出保留期（{inDays} 天）的旧审计已导出到 {lastExportPath}，原始记录未丢失。', 'Audit records older than the retention period ({inDays} days) were exported to {lastExportPath}.', {'inDays': AuditLogsDao.retention.inDays, 'lastExportPath': AuditLogsDao.lastExportPath}),
                          style: TextStyle(color: tc.textSub, fontSize: fMicro),
                        ),
                      ),
                      GestureDetector(
                        onTap: () => setState(() {
                          // 只清除提示标记，不动文件：导出物是用户的证据
                          AuditLogsDao.exportNoticePending = false;
                        }),
                        child: Padding(
                          padding: const EdgeInsets.only(left: 8),
                          child: Icon(Icons.close, size: 14, color: tc.textSub),
                        ),
                      ),
                    ],
                  ),
                ),
              // 搜索框：v4 §5 口径——34 高、rButton(2) 方角、canvas 底、focus run 边框+外环
              Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: pStandard, vertical: 8),
                child: InstrumentField(
                  height: _kSearchFieldHeight,
                  focusNode: _searchFocus,
                  padding: const EdgeInsets.only(left: 10),
                  child: TextField(
                    controller: _searchController,
                    focusNode: _searchFocus,
                    style: TextStyle(color: tc.textMain, fontSize: fBody),
                    cursorColor: tc.run,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 8),
                      hintText: l10n.auditLogSearchHint,
                      hintStyle: TextStyle(color: tc.textSub, fontSize: fSmall),
                      prefixIcon: Icon(Icons.search, size: 18, color: tc.textSub),
                      prefixIconConstraints:
                          const BoxConstraints(minWidth: 26, minHeight: 26),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              icon:
                                  Icon(Icons.clear, size: 18, color: tc.textSub),
                              onPressed: () {
                                _searchController.clear();
                                _searchQuery = '';
                                _applyFilter();
                              },
                            )
                          : null,
                    ),
                    onChanged: (value) {
                      _searchQuery = value.trim();
                      _applyFilter();
                    },
                  ),
                ),
              ),
              Expanded(
                child: _filteredLogs.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.history, size: 48, color: tc.textMuted),
                            const SizedBox(height: 8),
                            Text(
                                _searchQuery.isNotEmpty
                                    ? l10n.auditLogNoMatch
                                    : l10n.auditLogEmpty,
                                style: TextStyle(
                                    color: tc.textSub, fontSize: fBody)),
                          ],
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(
                            pStandard, 0, pStandard, pStandard),
                        itemCount: _filteredLogs.length,
                        itemBuilder: (context, index) {
                          final log = _filteredLogs[index];
                          return _buildLogCard(log);
                        },
                      ),
              ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLogCard(Map<String, dynamic> log) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final safetyLevel = log['safetyLevel'] as String? ?? 'unknown';
    final executed = log['executed'] as bool? ?? false;
    final timestamp = log['timestamp'] as String? ?? '';
    final command = log['command'] as String? ?? '';
    final hostId = log['hostId'] as String? ?? '';
    final output = log['output'] as String?;

    // 获取主机名
    final host = ref.read(hostsProvider.notifier).getHostById(hostId);
    // MCP 外部工具不属于任何主机，但有自己固定的伪主机 id（见
    // McpToolAdapter.auditHostId）。不翻译会直接显示成 "__mcp__"。
    final hostName = host?.name ??
        (hostId == McpToolAdapter.auditHostId
            ? UiText.t('MCP 工具', 'MCP tool')
            : hostId);

    String formattedTime = '';
    try {
      final dt = DateTime.parse(timestamp);
      formattedTime =
          '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} '
          '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
    } catch (_) {
      formattedTime = timestamp;
    }

    return Card(
      color: tc.card,
      elevation: 0,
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
            // 头部：安全等级徽标 + 时间 + 执行状态徽标（v4 §5：方角 2 状态槽）
            Row(
              children: [
                StatusBadge(
                  state: _safetyState(safetyLevel),
                  label: _safetyLabel(safetyLevel),
                  dense: true,
                  icon: _safetyIcon(safetyLevel),
                ),
                const Spacer(),
                Text(formattedTime,
                    style: TextStyle(
                        fontSize: fMicro,
                        color: tc.textSub,
                        fontFamily: kMonoFontFamily,
                        fontFamilyFallback: kMonoFontFallback,
                        fontFeatures: kTabularFigures)),
                const SizedBox(width: 8),
                StatusBadge(
                  state: executed
                      ? InstrumentState.done
                      : InstrumentState.blocked,
                  label: executed
                      ? l10n.auditLogExecuted
                      : l10n.auditLogNotExecuted,
                  dense: true,
                ),
              ],
            ),
            const SizedBox(height: 6),
            // 命令
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(pSmall),
              decoration: BoxDecoration(
                color: tc.bg,
                borderRadius: BorderRadius.circular(rXSmall),
              ),
              child: SelectableText(
                command,
                style: TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontFeatures: kTabularFigures,
                  fontSize: fMono,
                  color: tc.terminalGreen,
                ),
              ),
            ),
            // 主机名
            const SizedBox(height: 4),
            Row(
              children: [
                Icon(Icons.dns_outlined, size: 10, color: tc.textMuted),
                const SizedBox(width: 4),
                Text(hostName,
                    style: TextStyle(fontSize: fMicro, color: tc.textMuted)),
              ],
            ),
            // 输出（如果有）
            if (output != null && output.isNotEmpty) ...[
              const SizedBox(height: 6),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: EdgeInsets.zero,
                dense: true,
                title: Text(l10n.auditLogOutput,
                    style: TextStyle(fontSize: fMicro, color: tc.textMuted)),
                children: [
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 120),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: tc.bg,
                      borderRadius: BorderRadius.circular(rXSmall),
                    ),
                    child: SingleChildScrollView(
                      child: Text(
                        output,
                        style: TextStyle(
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                          fontFeatures: kTabularFigures,
                          fontSize: fMicro,
                          color: tc.textSub,
                        ),
                        maxLines: null,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
