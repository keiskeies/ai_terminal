import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/host_draft.dart';
import '../services/daos.dart';
import '../pages/host_edit_page.dart';

/// 连接草案列表页 / 面板。
///
/// 展示 AI 起草、等待用户处理的连接草案。每条提供「完善并保存」（跳转到
/// 预填好的主机编辑页，用户输入凭据）与「丢弃」。草案本身不含凭据，所以
/// 这里不存在"一键保存"——真正的落库必须经过主机编辑页。
class HostDraftsPanel extends StatefulWidget {
  final bool embedded;

  const HostDraftsPanel({super.key, this.embedded = false});

  @override
  State<HostDraftsPanel> createState() => _HostDraftsPanelState();
}

class _HostDraftsPanelState extends State<HostDraftsPanel> {
  List<HostDraft> _drafts = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    // 顺带清理过期草案（长时间未处理的，标记 expired 不再打扰用户）。
    await HostDraftsDao.expireStale();
    final list = await HostDraftsDao.getPending();
    if (!mounted) return;
    setState(() {
      _drafts = list;
      _loading = false;
    });
  }

  Future<void> _discard(HostDraft d) async {
    await HostDraftsDao.updateStatus(d.id, HostDraftStatus.rejected);
    await _load();
  }

  void _edit(HostDraft d) {
    // 预填非敏感字段；凭据由用户在编辑页输入，保存成功后草案自动标记 accepted。
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => HostEditPage(draft: d),
    )).then((_) => _load());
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
      appBar: AppBar(title: Text(UiText.t('连接草案', 'Connection drafts'))),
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
          Icon(Icons.playlist_add_outlined, size: 36, color: tc.textMuted),
          const SizedBox(height: 10),
          Text(
            UiText.t('没有待处理的连接草案', 'No pending connection drafts'),
            style: TextStyle(
                color: tc.textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            UiText.t(
              '让 AI 说"帮我加一台 xx 机器"，它会起草一条连接，由你补充凭据后保存。',
              'Ask the AI to "add host xx"; it drafts a connection for you to '
                  'complete with credentials and save.',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
        ],
      ),
    );
  }

  Widget _buildCard(ThemeColors tc, HostDraft d) {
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
              Icon(Icons.dns_outlined, size: 15, color: tc.run),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${d.name} · ${d.host}:${d.port}',
                  style: TextStyle(
                      color: tc.textMain,
                      fontSize: fBody,
                      fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${d.username} · ${d.authType == 'privateKey' ? UiText.t('私钥认证', 'private key') : UiText.t('密码认证', 'password')}'
            '${d.groupName != null ? ' · ${d.groupName}' : ''}',
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
          if (d.jumpHost != null && d.jumpHost!.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              '${UiText.t('跳板机', 'Jump')}: ${d.jumpUsername ?? ''}@${d.jumpHost}:${d.jumpPort}',
              style: TextStyle(color: tc.textSub, fontSize: fSmall),
            ),
          ],
          if (d.roleHint != null && d.roleHint!.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              '${UiText.t('角色', 'Role')}: ${d.roleHint}',
              style: TextStyle(color: tc.textSub, fontSize: fSmall),
            ),
          ],
          if (d.rationale.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: tc.runBg,
                borderRadius: BorderRadius.circular(rXSmall),
              ),
              child: Text(
                '${UiText.t('AI 依据', 'Why')}: ${d.rationale}',
                style: TextStyle(color: tc.textSub, fontSize: fSmall),
              ),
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
                onPressed: () => _edit(d),
                icon: const Icon(Icons.edit_outlined, size: 15),
                label: Text(UiText.t('完善并保存', 'Complete & save')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}