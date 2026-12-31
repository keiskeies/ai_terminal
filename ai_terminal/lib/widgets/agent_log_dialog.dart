import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../services/agent_engine.dart';
import '../core/app_toast.dart';
import '../core/ui_text.dart';
import '../core/l10n_holder.dart';

/// Agent 日志查看器对话框
///
/// 日志按 `[时间] [级别] [tag] 消息` 解析后再展示：级别和 tag 可过滤，
/// 还能只看本次任务。原始环形缓冲混着启动、旧任务和框架异常，不做过滤
/// 基本没法在里面找东西。
class AgentLogDialog extends StatefulWidget {
  const AgentLogDialog({super.key});

  @override
  State<AgentLogDialog> createState() => _AgentLogDialogState();
}

class _LogEntry {
  const _LogEntry({
    required this.raw,
    required this.time,
    required this.level,
    required this.tag,
    required this.message,
  });

  final String raw;
  final String time;
  final String level;
  final String tag;
  final String message;

  /// 不是日志头（例如历史遗留的栈帧行）时，级别/tag 为空，整行原文显示
  static final RegExp _pattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} [\d:.]+)\]\s+\[(INFO|DEBUG|WARN|ERROR)\]\s+\[([^\]]+)\]\s?(.*)$',
    dotAll: true,
  );

  static _LogEntry parse(String line) {
    final m = _pattern.firstMatch(line);
    if (m == null) {
      return _LogEntry(raw: line, time: '', level: '', tag: '', message: line);
    }
    return _LogEntry(
      raw: line,
      time: m.group(1)!,
      level: m.group(2)!,
      tag: m.group(3)!,
      message: m.group(4)!,
    );
  }
}

class _AgentLogDialogState extends State<AgentLogDialog> {
  List<_LogEntry> _all = const [];
  String _lastTail = '';
  final ScrollController _scrollController = ScrollController();
  bool _autoScroll = true;
  Timer? _refreshTimer;

  String? _levelFilter;
  String? _tagFilter;
  bool _currentTaskOnly = false;

  @override
  void initState() {
    super.initState();
    _loadLogs();
    _scrollController.addListener(() {
      if (!_scrollController.hasClients) return;
      final distanceFromBottom =
          _scrollController.position.maxScrollExtent - _scrollController.offset;
      if (distanceFromBottom > 120 && _autoScroll) {
        setState(() => _autoScroll = false);
      }
      if (distanceFromBottom <= 40 && !_autoScroll) {
        setState(() => _autoScroll = true);
      }
    });
    _refreshTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      final newLogs = agentLogger.getLogs();
      // 判定不能只看条数：日志是 1000 条的环形缓冲，满了之后长度恒定不变，
      // 只比长度会让这一屏永远停在满仓那一刻（表头读数与实际内容脱节）。
      // 缓冲只在尾部追加，所以「长度相同且末行相同」等价于「没有新日志」。
      final tail = newLogs.isEmpty ? '' : newLogs.last;
      if (newLogs.length != _all.length || tail != _lastTail) {
        _lastTail = tail;
        setState(() {
          _all = [for (final line in newLogs) _LogEntry.parse(line)];
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (_autoScroll && _scrollController.hasClients) {
            _scrollController.animateTo(
                _scrollController.position.maxScrollExtent,
                duration: animNormal,
                curve: Curves.easeOut);
          }
        });
      }
    });
  }

  void _loadLogs() {
    final lines = agentLogger.getLogs();
    _lastTail = lines.isEmpty ? '' : lines.last;
    _all = [for (final line in lines) _LogEntry.parse(line)];
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  List<String> get _tags {
    final tags = <String>{
      for (final e in _all)
        if (e.tag.isNotEmpty) e.tag,
    }.toList()
      ..sort();
    return tags;
  }

  List<_LogEntry> get _visible {
    var list = _all;
    if (_currentTaskOnly) {
      final start = list.lastIndexWhere(
          (e) => e.tag == 'AgentEngine' && e.message.contains('=== 开始任务 ==='));
      if (start >= 0) list = list.sublist(start);
    }
    if (_levelFilter != null) {
      list = [
        for (final e in list)
          if (e.level == _levelFilter) e
      ];
    }
    if (_tagFilter != null) {
      list = [
        for (final e in list)
          if (e.tag == _tagFilter) e
      ];
    }
    return list;
  }

  Color _levelColor(_LogEntry e, ThemeColors tc) {
    switch (e.level) {
      case 'ERROR':
        return tc.error;
      case 'WARN':
        return tc.warn;
      case 'DEBUG':
        return tc.textMuted;
      case 'INFO':
        return tc.textBody;
      default:
        return tc.textMuted;
    }
  }

  Widget _levelChip(String label, String? level, ThemeColors tc) {
    final selected = _levelFilter == level;
    return GestureDetector(
      onTap: () => setState(() => _levelFilter = level),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          // v4 方角筛选贴片：选中 = runWash 底 + run 边 + run 字。
          color: selected ? tc.runBg : Colors.transparent,
          borderRadius: BorderRadius.circular(rXSmall),
          border: Border.all(
            color: selected ? tc.run : tc.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: fMicro,
            fontFamily: kMonoFontFamily,
            fontFamilyFallback: kMonoFontFallback,
            color: selected ? tc.run : tc.textSub,
            fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final visible = _visible;
    final screenWidth = MediaQuery.sizeOf(context).width;
    // 手机宽度按 0.78 折算只有 ~300 逻辑像素，表头那几项（图标 + 标题 + 条数 +
    // 两个按钮） intrinsic 宽度就超了；窄屏让日志器基本占满宽度。
    final dialogWidth = screenWidth * (screenWidth < 520 ? 0.94 : 0.78);
    return Dialog(
      // v4 modal：s1 底 + rLarge + 1px 强描边 + 无 elevation。
      backgroundColor: tc.card,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rLarge),
        side: BorderSide(color: tc.borderStrong),
      ),
      child: Container(
        width: dialogWidth,
        height: MediaQuery.sizeOf(context).height * 0.7,
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.terminal, color: tc.run, size: 18),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(UiText.t('Agent 日志', 'Agent logs'),
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: TextStyle(
                          color: tc.textMain,
                          fontSize: fBody,
                          fontWeight: FontWeight.w700,
                          letterSpacing: fBody * kTrackingTitle)),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(L10n.str.ut_7234d250c6(_all.length, visible.length),
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: TextStyle(color: tc.textMuted, fontSize: fMicro)),
                ),
                const Spacer(),
                IconButton(
                  tooltip: UiText.t('复制当前筛选结果', 'Copy filtered view'),
                  icon: Icon(Icons.copy_all, color: tc.textSub, size: 16),
                  onPressed: () async {
                    final ctx = context;
                    await Clipboard.setData(ClipboardData(
                        text: visible.map((e) => e.raw).join('\n')));
                    if (!ctx.mounted) return;
                    showTopSnackBar(
                      ctx,
                      SnackBar(
                        content: Text(L10n.str.ut_0b13faa29b(visible.length),
                            style: const TextStyle(fontSize: fBody)),
                        duration: const Duration(seconds: 1),
                      ),
                    );
                  },
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                ),
                IconButton(
                  icon: Icon(Icons.close, color: tc.textSub, size: 18),
                  onPressed: () => Navigator.of(context).pop(),
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _levelChip('全部', null, tc),
                _levelChip('INFO', 'INFO', tc),
                _levelChip('WARN', 'WARN', tc),
                _levelChip('ERROR', 'ERROR', tc),
                _levelChip('DEBUG', 'DEBUG', tc),
                const SizedBox(width: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(rXSmall),
                    border: Border.all(color: tc.border),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String?>(
                      value: _tagFilter,
                      isDense: true,
                      dropdownColor: tc.cardElevated,
                      icon: Icon(Icons.arrow_drop_down,
                          size: 16, color: tc.textSub),
                      style: TextStyle(
                          fontSize: fMicro,
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                          color: tc.textSub),
                      hint: Text(UiText.t('全部 tag', 'All tags'),
                          style:
                              TextStyle(fontSize: fMicro, color: tc.textSub)),
                      items: [
                        DropdownMenuItem<String?>(
                            value: null,
                            child: Text(UiText.t('全部 tag', 'All tags'))),
                        for (final tag in _tags)
                          DropdownMenuItem<String?>(
                              value: tag,
                              child: Text(tag,
                                  style: const TextStyle(fontSize: fMicro))),
                      ],
                      onChanged: (v) => setState(() => _tagFilter = v),
                    ),
                  ),
                ),
                // 只看本次任务：从最后一条「开始任务」截断，旧任务和启动日志不再混进来
                GestureDetector(
                  onTap: () =>
                      setState(() => _currentTaskOnly = !_currentTaskOnly),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: _currentTaskOnly
                          ? tc.runBg
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(rXSmall),
                      border: Border.all(
                        color: _currentTaskOnly ? tc.run : tc.border,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _currentTaskOnly
                              ? Icons.check_box_outlined
                              : Icons.check_box_outline_blank,
                          size: 13,
                          color: _currentTaskOnly ? tc.run : tc.textSub,
                        ),
                        const SizedBox(width: 4),
                        Text(UiText.t('只看本次任务', 'This task only'),
                            style: TextStyle(
                                fontSize: fMicro,
                                color: _currentTaskOnly
                                    ? tc.run
                                    : tc.textSub)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            Divider(color: tc.hairline, height: 16),
            Expanded(
              child: Stack(
                children: [
                  Container(
                    decoration: BoxDecoration(
                      // 设计稿 .diff：canvas 底 + hairline 细线 rXSmall。
                      color: tc.bg,
                      borderRadius: BorderRadius.circular(rXSmall),
                      border: Border.all(color: tc.hairline),
                    ),
                    child: SelectionArea(
                      child: ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.all(8),
                        itemCount: visible.length,
                        itemBuilder: (context, index) {
                          final e = visible[index];
                          final color = _levelColor(e, tc);
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1),
                            child: Text.rich(
                              TextSpan(children: [
                                if (e.time.isNotEmpty)
                                  TextSpan(
                                    text: '${e.time.substring(11)}  ',
                                    style: TextStyle(color: tc.textMuted),
                                  ),
                                if (e.tag.isNotEmpty) ...[
                                  TextSpan(
                                    text: '${e.tag}  ',
                                    style: TextStyle(color: tc.run),
                                  ),
                                ],
                                TextSpan(
                                    text: e.message,
                                    style: TextStyle(color: color)),
                              ]),
                              style: const TextStyle(
                                fontFamily: kMonoFontFamily,
                                fontFamilyFallback: kMonoFontFallback,
                                fontSize: fMicro,
                                height: 1.45,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  if (!_autoScroll)
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: GestureDetector(
                        onTap: () {
                          _autoScroll = true;
                          if (_scrollController.hasClients) {
                            _scrollController.animateTo(
                                _scrollController.position.maxScrollExtent,
                                duration: animNormal,
                                curve: Curves.easeOut);
                          }
                        },
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            // v4 方角：s3 底 + 细边，无硬编码黑影（浮层阴影走 tc.shadowFloat）。
                            color: tc.cardElevated,
                            borderRadius: BorderRadius.circular(rXSmall),
                            border: Border.all(color: tc.border),
                            boxShadow: tc.shadowFloat,
                          ),
                          child: Icon(Icons.keyboard_arrow_down,
                              size: 18, color: tc.textSub),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
