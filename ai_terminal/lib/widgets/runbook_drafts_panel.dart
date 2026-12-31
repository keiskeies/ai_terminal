import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/runbook.dart';
import '../models/runbook_draft.dart';
import '../providers/runbook_provider.dart';
import '../services/daos.dart';
import 'runbook_icon.dart';

/// 工作流草案面板：展示 AI 起草、等待确认的 runbook。
///
/// 与连接草案同构——"AI 起草、用户拍板"。确认后才写入 runbooks 模板库，
/// 丢弃则不留下任何记录（草案行标记 rejected，不进模板库）。
class RunbookDraftsPanel extends ConsumerStatefulWidget {
  final bool embedded;

  const RunbookDraftsPanel({super.key, this.embedded = false});

  @override
  ConsumerState<RunbookDraftsPanel> createState() => _RunbookDraftsPanelState();
}

class _RunbookDraftsPanelState extends ConsumerState<RunbookDraftsPanel> {
  List<RunbookDraft> _drafts = [];
  bool _loading = true;

  /// 保存前的"危险动机"提示模式（§8.3）。
  ///
  /// 只提示、不阻断：真正的拦截由执行时的 SafetyGuard / CommandAnalyzer
  /// 负责。这里的价值是让用户在**固化模板**这一步就看见"这条会关掉防护"，
  /// 而不是等某次定时执行时才被安全策略拦下。
  /// 刻意只匹配明确的削弱防护动作，避免把"重启防火墙"这类正常运维误报。
  static final RegExp _securityWeakening = RegExp(
    r'(ufw\s+disable|iptables\s+-F\b|setenforce\s+0|'
    r'systemctl\s+(stop|disable)\s+(firewalld|ufw|fail2ban)|'
    r'chmod\s+-R\s+777\s+/)',
    caseSensitive: false,
  );

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await RunbookDraftsDao.expireStale();
    final list = await RunbookDraftsDao.getPending();
    if (!mounted) return;
    setState(() {
      _drafts = list;
      _loading = false;
    });
  }

  Future<void> _accept(RunbookDraft d) async {
    if (_securityWeakening.hasMatch(d.content)) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(UiText.t('这条模板可能削弱安全防护',
              'This template may weaken security')),
          content: Text(UiText.t(
            '内容里包含关闭防火墙 / 放开权限一类的命令。保存后不会自动执行，'
            '但之后运行或定时执行时会按模板内容生效。\n\n'
            '仍然保存为工作流？',
            'The content contains commands that disable a firewall or open up '
                'permissions. Saving does not run it, but later manual or '
                'scheduled runs will execute it as written.\n\nSave anyway?',
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(UiText.t('取消', 'Cancel')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(UiText.t('仍然保存', 'Save anyway')),
            ),
          ],
        ),
      );
      if (proceed != true) return;
    }
    // 真正落库：由 UI 分配正式 id 并写入 runbooks。
    final runbook = d.toRunbook(id: 'rb-${DateTime.now().microsecondsSinceEpoch}');
    await ref.read(runbooksProvider.notifier).addRunbook(runbook);
    await RunbookDraftsDao.updateStatus(d.id, RunbookDraftStatus.accepted);
    await _load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(UiText.form('已保存工作流「{name}」', 'Saved workflow "{name}"', {'name': d.name}))),
      );
    }
  }

  Future<void> _discard(RunbookDraft d) async {
    await RunbookDraftsDao.updateStatus(
        d.id, RunbookDraftStatus.rejected);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : _drafts.isEmpty
            ? _buildEmpty(tc)
            : ListView.separated(
                padding: const EdgeInsets.all(pStandard),
                itemCount: _drafts.length,
                separatorBuilder: (_, __) => const SizedBox(height: pSmall),
                itemBuilder: (context, i) => _buildCard(tc, _drafts[i]),
              );

    if (widget.embedded) return body;
    return Scaffold(
      appBar: AppBar(title: Text(UiText.t('工作流草案', 'Workflow drafts'))),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: body,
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
          Icon(Icons.auto_awesome_motion_outlined,
              size: 36, color: tc.textMuted),
          const SizedBox(height: 10),
          Text(
            UiText.t('没有待确认的工作流草案', 'No pending workflow drafts'),
            style: TextStyle(
                color: tc.textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            UiText.t(
              '完成一次可复用的部署/巡检后，AI 会提议把它沉淀为工作流模板。',
              'After a reusable deploy or inspection, the AI will propose a '
                  'workflow template.',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
        ],
      ),
    );
  }

  Widget _buildCard(ThemeColors tc, RunbookDraft d) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        // v4：草案卡是列表数据卡，s1 底 + rCard + 1px line，无阴影。
        color: tc.card,
        borderRadius: BorderRadius.circular(rCard),
        border: Border.all(color: tc.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // 草案的 icon 来自 AI 起草/老数据，统一经 RunbookIcon 映射（emoji
              // 与 material:xxx 都认）；原 emoji 字号 16，图标取同档 16。
              RunbookIcon(icon: d.icon, size: 16, color: tc.textSub),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  d.name,
                  style: TextStyle(
                      color: tc.textMain,
                      fontSize: fBody,
                      fontWeight: FontWeight.w600),
                ),
              ),
              _badge(tc, d.type == RunbookType.command
                  ? UiText.t('命令', 'command')
                  : UiText.t('AI 执行', 'agent')),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${UiText.t('分类', 'Category')}: ${d.category.name}'
            '${d.description == null ? '' : ' · ${d.description}'}',
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              // 工作流正文是命令/步骤文本：inset 底 + mono 等宽，与终端/代码块同层。
              color: tc.terminalBg,
              borderRadius: BorderRadius.circular(rInput),
              border: Border.all(color: tc.border),
            ),
            child: Text(
              d.content,
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: tc.textBody,
                  fontSize: fSmall,
                  height: 1.35,
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback),
            ),
          ),
          if (d.rationale.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              '${UiText.t('AI 依据', 'Why')}: ${d.rationale}',
              style: TextStyle(color: tc.textSub, fontSize: fSmall),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              TextButton(
                onPressed: () => _discard(d),
                child: Text(UiText.t('丢弃', 'Discard')),
              ),
              const Spacer(),
              FilledButton.icon(
                onPressed: () => _accept(d),
                icon: const Icon(Icons.check, size: 15),
                label: Text(UiText.t('保存为工作流', 'Save workflow')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _badge(ThemeColors tc, String text) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: tc.runBg,
          borderRadius: BorderRadius.circular(rXSmall),
        ),
        child: Text(
          text,
          style: TextStyle(
              color: tc.run, fontSize: fMicro, fontWeight: FontWeight.w600),
        ),
      );
}