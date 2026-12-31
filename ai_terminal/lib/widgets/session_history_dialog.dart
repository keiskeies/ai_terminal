import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../l10n/app_localizations.dart';
import '../providers/agent_provider.dart';
import '../services/conversation_service.dart';
import '../models/conversation.dart';

/// 列表行选中态左侧内嵌条宽度：与 v4 焦点环/面板选中条同口径 2px。
const double _kSelectedRowBarWidth = 2;

/// 会话历史对话框
class SessionHistoryDialog extends ConsumerStatefulWidget {
  const SessionHistoryDialog({super.key});

  @override
  ConsumerState<SessionHistoryDialog> createState() =>
      _SessionHistoryDialogState();
}

class _SessionHistoryDialogState extends ConsumerState<SessionHistoryDialog> {
  List<Conversation> _sessions = [];
  String? _activeId;
  final ConversationService _convService = ConversationService();

  @override
  void initState() {
    super.initState();
    _loadSessions();
  }

  void _loadSessions() {
    final agentState = ref.read(agentProvider);
    final hostId = agentState.hostId ?? 'local';
    setState(() {
      _sessions = _convService.listSessions(hostId);
      _activeId = agentState.conversationId;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    return Dialog(
      // v4 modal：s1 底 + rLarge + 1px 强描边 + 无 elevation。
      backgroundColor: tc.card,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rLarge),
        side: BorderSide(color: tc.borderStrong),
      ),
      child: Container(
        width: MediaQuery.sizeOf(context).width * 0.55,
        height: MediaQuery.sizeOf(context).height * 0.7,
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.history, color: tc.run, size: 18),
                const SizedBox(width: 8),
                Text(l10n.terminalSessionHistory,
                    style: TextStyle(
                        color: tc.textMain,
                        fontSize: fBody,
                        fontWeight: FontWeight.w700,
                        letterSpacing: fBody * kTrackingTitle)),
                const Spacer(),
                // 新建会话按钮
                TextButton.icon(
                  onPressed: () async {
                    final ctx = context;
                    await ref.read(agentProvider.notifier).newSession();
                    if (!ctx.mounted) return;
                    Navigator.of(ctx).pop();
                  },
                  icon: Icon(Icons.add, size: 14, color: tc.run),
                  label: Text(l10n.sessionNew,
                      style: TextStyle(fontSize: fSmall, color: tc.run)),
                  style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: Size.zero,
                  ),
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
            Divider(color: tc.hairline, height: 16),
            Expanded(
              child: _sessions.isEmpty
                  ? Center(
                      child: Text(l10n.sessionNoSessions,
                          style:
                              TextStyle(color: tc.textMuted, fontSize: fBody)))
                  : ListView.builder(
                      itemCount: _sessions.length,
                      itemBuilder: (context, index) {
                        final conv = _sessions[index];
                        final isActive = conv.id == _activeId;
                        return _buildSessionTile(conv, isActive, tc);
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSessionTile(Conversation conv, bool isActive, ThemeColors tc) {
    final l10n = AppLocalizations.of(context)!;
    final msgCount = conv.messages.length;
    final hasSummary = conv.summary != null && conv.summary!.isNotEmpty;
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        // v4 列表行选中：s2 底 + 左侧 2px 运行蓝内嵌条 + 强边；未选中透明底 + 细边。
        color: isActive ? tc.dataCard : Colors.transparent,
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(
          color: isActive ? tc.borderStrong : tc.border,
        ),
      ),
      foregroundDecoration: isActive
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(rXSmall),
              border: Border(
                left: BorderSide(color: tc.run, width: _kSelectedRowBarWidth),
              ),
            )
          : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(rXSmall),
        onTap: () async {
          await ref.read(agentProvider.notifier).switchSession(conv.id);
          // 选完就回到会话本身：弹窗继续悬浮会挡住刚加载出来的回答
          if (!mounted) return;
          Navigator.of(context).pop();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (isActive)
                          Container(
                            width: 6,
                            height: 6,
                            margin: const EdgeInsets.only(right: 6, top: 6),
                            decoration: BoxDecoration(
                              color: tc.run,
                              shape: BoxShape.circle,
                            ),
                          ),
                        Expanded(
                          child: Text(
                            conv.listDisplayTitle,
                            style: TextStyle(
                              color: isActive ? tc.textMain : tc.textBody,
                              fontSize: fBody,
                              fontWeight:
                                  isActive ? FontWeight.w600 : FontWeight.w500,
                              height: 1.3,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Text(
                          '${conv.updatedAt.month}/${conv.updatedAt.day} ${conv.updatedAt.hour.toString().padLeft(2, '0')}:${conv.updatedAt.minute.toString().padLeft(2, '0')}',
                          style: TextStyle(
                              color: tc.textMuted,
                              fontSize: fMini,
                              fontFamily: kMonoFontFamily,
                              fontFamilyFallback: kMonoFontFallback,
                              fontFeatures: kTabularFigures),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          l10n.sessionMessageCount(msgCount),
                          style:
                              TextStyle(color: tc.textMuted, fontSize: fMicro),
                        ),
                        if (hasSummary) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              // 状态贴片：accentWash 底 + accent 字 + rXSmall 方角。
                              color: tc.accentBg,
                              borderRadius: BorderRadius.circular(rXSmall),
                              border: Border.all(color: tc.okLine),
                            ),
                            child: Text(
                              l10n.sessionCompressed,
                              style: TextStyle(
                                  color: tc.ok,
                                  fontSize: fMini,
                                  fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              // 重命名按钮
              IconButton(
                icon: Icon(Icons.edit_outlined, size: 14, color: tc.textSub),
                onPressed: () => _showRenameDialog(conv),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                tooltip: l10n.sessionRename,
              ),
              // 删除按钮
              IconButton(
                icon: Icon(Icons.delete_outline, size: 14, color: tc.textSub),
                onPressed: () => _confirmDelete(conv),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                tooltip: l10n.delete,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showRenameDialog(Conversation conv) {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    // 回填用未截断的 displayTitle：这里若用 listDisplayTitle，超过 60 字的
    // 标题会带着省略号进输入框，用户直接保存就把「…」写进真实标题了。
    final controller = TextEditingController(text: conv.displayTitle);
    showDialog(
      context: context,
      // v4：蒙层 tc.scrim + dialogTheme（s1 底 / rLarge / borderStrong / 无 elevation）。
      barrierColor: tc.scrim,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.sessionRenameTitle,
            style: TextStyle(
                color: ThemeColors.of(context).textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w700,
                letterSpacing: fBody * kTrackingTitle)),
        content: TextField(
          controller: controller,
          autofocus: true,
          cursorColor: tc.run,
          style: TextStyle(
              color: ThemeColors.of(context).textMain, fontSize: fBody),
          decoration: InputDecoration(
            hintText: l10n.sessionRenameHint,
            hintStyle: TextStyle(color: ThemeColors.of(context).textMuted),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel,
                style: TextStyle(
                    color: ThemeColors.of(context).textSub, fontSize: fBody)),
          ),
          ElevatedButton(
            onPressed: () async {
              final title = controller.text.trim();
              if (title.isNotEmpty) {
                await _convService.rename(conv.id, title);
                _loadSessions();
              }
              if (!ctx.mounted) return;
              Navigator.pop(ctx);
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: tc.run, foregroundColor: tc.onAccent),
            child: Text(l10n.save, style: const TextStyle(fontSize: fBody)),
          ),
        ],
      ),
    );
  }

  void _confirmDelete(Conversation conv) {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    showDialog(
      context: context,
      barrierColor: tc.scrim,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.sessionDeleteTitle,
            style: TextStyle(
                color: ThemeColors.of(context).textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w700,
                letterSpacing: fBody * kTrackingTitle)),
        // 与列表展示同一口径（60 字截断），用户手动改过的超长标题不会把弹窗顶高
        content: Text(l10n.sessionDeleteConfirm(conv.listDisplayTitle),
            style: TextStyle(
                color: ThemeColors.of(context).textSub, fontSize: fSmall)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel,
                style: TextStyle(
                    color: ThemeColors.of(context).textSub, fontSize: fBody)),
          ),
          ElevatedButton(
            onPressed: () async {
              await ref.read(agentProvider.notifier).deleteSession(conv.id);
              if (!ctx.mounted) return;
              Navigator.pop(ctx);
              _loadSessions();
            },
            style: ElevatedButton.styleFrom(
                backgroundColor: tc.error, foregroundColor: tc.onAccent),
            child: Text(l10n.delete, style: const TextStyle(fontSize: fBody)),
          ),
        ],
      ),
    );
  }
}
