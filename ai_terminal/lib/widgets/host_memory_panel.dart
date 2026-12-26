import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/host_memory.dart';
import '../services/daos.dart';
import '../services/host_memory_rules.dart';
import '../utils/audit_logger.dart';

/// 主机记忆管理面板 —— 可见、可编辑、可删除、可晋升。
///
/// 设计原则（来自 Cursor 2.1 移除自动 Memories 的教训）：自动沉淀的记忆
/// 如果用户看不见、改不了、删不掉，就会被当成噪声并被整体关闭。因此记忆
/// 必须像普通数据一样可浏览和操作。
///
/// 本组件自包含（只依赖 hostId + group），可嵌在主机详情页、设置页或单独
/// 路由；不持有连接，不依赖 Agent 引擎。
class HostMemoryPanel extends StatefulWidget {
  final String hostId;
  final String? group;

  /// 可选：点击"晋升为规范"时的回调。为空时隐藏该操作。
  final void Function(HostMemory memory)? onPromoteToRule;

  const HostMemoryPanel({
    super.key,
    required this.hostId,
    this.group,
    this.onPromoteToRule,
  });

  @override
  State<HostMemoryPanel> createState() => _HostMemoryPanelState();
}

class _HostMemoryPanelState extends State<HostMemoryPanel> {
  bool _loading = true;

  /// 当前有效 + 已过期的全部可见条目（不含被取代的历史，历史走版本入口）
  List<HostMemory> _items = [];

  /// 种类过滤（null = 全部）。列表保持注入分数顺序——"用户看到的就是 AI
  /// 看到的"比按 kind 分块更可信；分类用过滤条提供，不打断排序。
  HostMemoryKind? _kindFilter;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final now = DateTime.now();
    final all = <HostMemory>[
      ...HostMemoriesDao.activeByScope(HostMemoryScope.host, widget.hostId),
      if (widget.group != null && widget.group!.isNotEmpty)
        ...HostMemoriesDao.activeByScope(
            HostMemoryScope.group, widget.group!),
      ...HostMemoriesDao.activeByScope(
          HostMemoryScope.global, HostMemoriesDao.globalScopeId),
      // 已过期的也展示（灰显），便于用户察觉"这条已经不可用了"
      ...HostMemoriesDao.cached.where((m) =>
          m.supersededBy == null &&
          m.isExpiredAt(now) &&
          _belongsToScope(m)),
    ];
    // 按分数排序，与注入顺序一致，让用户看到的就是 AI 看到的
    all.sort((a, b) =>
        HostMemoryRules.score(b, now).compareTo(HostMemoryRules.score(a, now)));
    // 过滤中的种类被删空后自动回到"全部"，避免停留在空白列表上
    if (_kindFilter != null && !all.any((m) => m.kind == _kindFilter)) {
      _kindFilter = null;
    }
    if (!mounted) return;
    setState(() {
      _items = all;
      _loading = false;
    });
  }

  bool _belongsToScope(HostMemory m) {
    switch (m.scope) {
      case HostMemoryScope.host:
        return m.scopeId == widget.hostId;
      case HostMemoryScope.group:
        return widget.group != null && m.scopeId == widget.group;
      case HostMemoryScope.global:
        return m.scopeId == HostMemoriesDao.globalScopeId;
    }
  }

  /// 写操作统一包一层：DAO 抛错必须让用户看见（R8）。
  ///
  /// 之前这几个方法直接把异常抛回按钮的 `onPressed`，Flutter 只往控制台打一条
  /// red error —— 面板停在原列表上，用户以为删掉了/改好了，下次注入才发现那条
  /// 记忆还在。这里给一条带原因的提示，并且**不**刷新列表：写没成功，旧状态
  /// 就是当前真实状态，刷新一遍只会让人以为操作生效了。
  /// 审计侧不必包：[AuditLogger.log] 自己吞异常并打日志，从不抛。
  Future<void> _guardWrite(String label, Future<void> Function() op) async {
    try {
      await op();
    } catch (e) {
      _snack(UiText.form('{label}失败：{e}', '{label} failed: {e}', {'label': label, 'e': e}));
    }
  }

  Future<void> _delete(HostMemory m) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(UiText.t('删除这条记忆？', 'Delete this memory?')),
        content: Text(m.content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(UiText.t('删除', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _guardWrite(UiText.t('删除', 'Delete'), () async {
      await HostMemoriesDao.delete(m.id);
      await _audit(m, 'memory_deleted:${m.memKey}');
      await _load();
    });
  }

  /// 记忆的增删改留痕（§4.8）。
  ///
  /// 只记 id/key/种类/作用域/来源，不记正文 —— 被删内容若以明文继续留在审计
  /// 库里，等于"删除"没生效；而面板本来就能看到当前状态，正文并无审计价值。
  Future<void> _audit(HostMemory m, String command) => AuditLogger.log(
        // global 作用域的 scopeId 就是 '*'（HostMemoriesDao.globalScopeId），
        // 因此缺失 hostId 时直接回落 scopeId 即可，不必再按作用域分支。
        hostId: m.hostId ?? m.scopeId,
        command: command,
        safetyLevel: 'safe',
        executed: true,
        metadata: {
          'memoryId': m.id,
          'scope': m.scope.name,
          'kind': m.kind.name,
          'source': m.source.name,
        },
      );

  Future<void> _edit(HostMemory m) async {
    final controller = TextEditingController(text: m.content);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(UiText.t('编辑记忆', 'Edit memory')),
        content: TextField(
          controller: controller,
          maxLines: 4,
          maxLength: HostMemoryRules.maxContentChars,
          decoration: InputDecoration(
            labelText: UiText.t('内容', 'Content'),
            helperText: UiText.t('保存后置信度置为 1.0 并标记已核对',
                'Saving marks it verified with confidence 1.0'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(UiText.t('保存', 'Save')),
          ),
        ],
      ),
    );
    if (result == null || result.isEmpty) return;
    final validation = HostMemoryRules.validateContent(result);
    if (!validation.ok) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(validation.error ?? '')),          );
      return;
    }
    // 用户编辑过 = 内容与意图都归用户：source 改为 user，
    // 与入口 C（用户手动添加/编辑）的语义一致（§4.4）。
    final now = DateTime.now();
    // 编辑生成**新 id** 而不是原地改：同 id 走 upsertVersioned 会让这一行
    // 先被自己取代、再被 REPLACE 覆盖，瞬时窗口内该 key 没有有效版本，且
    // 编辑前的正文从版本链里消失（§4.5 承诺编辑形成版本取代）。
    //
    // 已过有效期的条目（含被 AI 淡忘的）编辑后重新计时：否则用户在一条
    // 过期记忆上改完仍然不参与注入，看起来像"改了没生效"。
    final revalidate = m.isExpiredAt(now);
    final updated = HostMemory(
      id: HostMemoryRules.newMemoryId(now: now),
      scope: m.scope,
      scopeId: m.scopeId,
      hostId: m.hostId,
      kind: m.kind,
      memKey: m.memKey,
      content: validation.sanitized,
      source: HostMemorySource.user,
      taskId: m.taskId,
      conversationId: m.conversationId,
      confidence: 1.0,
      importance: m.importance,
      // 命中数跟着走：注入分数靠它排序，清零会让用户刚编辑的条目当场掉出注入
      hitCount: m.hitCount,
      lastUsedAt: m.lastUsedAt,
      verifiedAt: now,
      validFrom: revalidate ? now : m.validFrom,
      validTo: revalidate
          ? HostMemoryRules.computeValidTo(kind: m.kind, from: now)
          : m.validTo,
      createdAt: now,
      updatedAt: now,
    );
    await _guardWrite(UiText.t('保存', 'Save'), () async {
      await HostMemoriesDao.upsertVersioned(updated);
      await _audit(updated, 'memory_updated:${m.memKey}');
      await _load();
    });
  }

  Future<void> _restore(HostMemory m) async {
    await _guardWrite(UiText.t('恢复', 'Restore'), () async {
      await HostMemoriesDao.restore(m.id);
      // 恢复与淡忘是一对相反动作，缺一侧的留痕就查不出"这条事实为什么又出现了"。
      await _audit(m, 'memory_restored:${m.memKey}');
      await _load();
    });
  }

  /// 复核一条待复核记忆：把置信度提到 1.0，使其恢复参与自动注入。
  Future<void> _verify(HostMemory m) async {
    await _guardWrite(UiText.t('复核', 'Verify'), () async {
      await HostMemoriesDao.markVerified(m.id, now: DateTime.now());
      // 待复核通常是"内容像指令"被自动降级 —— 人工核对通过必须单独留痕，
      // 否则日后看到一条高置信度的可疑事实，无法判断它是自动写的还是有人背书过。
      await _audit(m, 'memory_verified:${m.memKey}');
      await _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(pStandard),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final kinds = <HostMemoryKind>{for (final m in _items) m.kind}.toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    final visible = _kindFilter == null
        ? _items
        : _items.where((m) => m.kind == _kindFilter).toList();
    final header = Padding(
      padding: const EdgeInsets.fromLTRB(pStandard, pStandard, pStandard, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (kinds.isEmpty)
            const Spacer()
          else
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  _kindChip(tc, null, UiText.t('全部', 'All')),
                  for (final k in kinds) _kindChip(tc, k, k.name),
                ],
              ),
            ),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            onPressed: _add,
            icon: const Icon(Icons.add, size: 15),
            label: Text(UiText.t('添加记忆', 'Add memory'),
                style: const TextStyle(fontSize: fSmall)),
          ),
        ],
      ),
    );
    if (_items.isEmpty) {
      return Column(children: [header, _buildEmpty(tc)]);
    }
    return Column(
      children: [
        header,
        Flexible(
          // 用可滚动列表：单主机记忆上限 200 条，全部不滚动会直接溢出屏幕
          child: ListView.separated(
            padding: const EdgeInsets.all(pStandard),
            itemCount: visible.length,
            separatorBuilder: (_, __) => const SizedBox(height: pSmall),
            itemBuilder: (context, i) => _buildTile(tc, visible[i]),
          ),
        ),
      ],
    );
  }

  Widget _kindChip(ThemeColors tc, HostMemoryKind? kind, String label) {
    final selected = _kindFilter == kind;
    return ChoiceChip(
      label: Text(label,
          style: TextStyle(
              fontSize: fMicro, color: selected ? tc.brand : tc.textSub)),
      selected: selected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      side: BorderSide(color: selected ? tc.brand : tc.border),
      backgroundColor: tc.agentCardFill,
      selectedColor: tc.brand.withValues(alpha: 0.12),
      onSelected: (_) => setState(() => _kindFilter = kind),
    );
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  /// 用户手动添加（入口 C）：source=user、confidence=1.0、owner 为本机。
  Future<void> _add() async {
    var kind = HostMemoryKind.fact;
    final keyCtl = TextEditingController();
    final contentCtl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setInner) => AlertDialog(
          title: Text(UiText.t('添加记忆', 'Add memory')),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<HostMemoryKind>(
                  initialValue: kind,
                  decoration: InputDecoration(
                      labelText: UiText.t('种类', 'Kind')),
                  items: [
                    for (final k in HostMemoryKind.values)
                      DropdownMenuItem(value: k, child: Text(k.name)),
                  ],
                  onChanged: (v) => setInner(() => kind = v ?? kind),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: keyCtl,
                  maxLength: HostMemoryRules.maxKeyChars,
                  decoration: InputDecoration(
                    labelText:
                        UiText.t('键（如 deploy_method）', 'Key (e.g. deploy_method)'),
                  ),
                ),
                TextField(
                  controller: contentCtl,
                  maxLines: 4,
                  maxLength: HostMemoryRules.maxContentChars,
                  decoration: InputDecoration(
                      labelText: UiText.t('内容', 'Content')),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(UiText.t('取消', 'Cancel')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(UiText.t('保存', 'Save')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return;

    final key = HostMemoryRules.normalizeKey(keyCtl.text);
    if (key == null) {
      _snack(UiText.t('键不合法：只能用字母/数字/下划线，且不超过 64 字符',
          'Invalid key: letters, digits and underscores only, up to 64 chars'));
      return;
    }
    final validation = HostMemoryRules.validateContent(contentCtl.text);
    if (!validation.ok) {
      _snack(validation.error ?? '');
      return;
    }
    final now = DateTime.now();
    final memory = HostMemory(
      // 用户操作是串行的，微秒时间戳足以避免同一次编辑里产生重复 id；
      // 真正的唯一性约束在 (scope, scopeId, memKey) 的活跃部分索引上。
      id: HostMemoryRules.newMemoryId(now: now),
      scope: HostMemoryScope.host,
      scopeId: widget.hostId,
      hostId: widget.hostId,
      kind: kind,
      memKey: key,
      content: validation.sanitized,
      source: HostMemorySource.user,
      confidence: 1.0,
      importance: kind.defaultImportance,
      verifiedAt: now,
      validFrom: now,
      validTo: HostMemoryRules.computeValidTo(kind: kind, from: now),
      createdAt: now,
      updatedAt: now,
    );
    await _guardWrite(UiText.t('添加', 'Add'), () async {
      await HostMemoriesDao.upsertVersioned(memory);
      await AuditLogger.log(
        hostId: widget.hostId,
        command: 'memory_added:$key',
        safetyLevel: 'safe',
        executed: true,
        metadata: {
          'memoryId': memory.id,
          'kind': kind.name,
          'scope': memory.scope.name,
          'source': HostMemorySource.user.name,
        },
      );
      await _load();
    });
  }

  /// 同一 (scope, scopeId, memKey) 下的其他版本（含被取代的历史）。
  ///
  /// 冲突不会自动裁决（§4.5）：这里只把"它以前怎么说"摊开给用户看，
  /// 怎么取舍仍由人决定。
  List<HostMemory> _versionsOf(HostMemory m) {
    final list = HostMemoriesDao.cached
        .where((x) =>
            x.id != m.id &&
            x.scope == m.scope &&
            x.scopeId == m.scopeId &&
            x.memKey == m.memKey)
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list;
  }

  Future<void> _showVersions(HostMemory m) async {
    final tc = ThemeColors.of(context);
    final versions = _versionsOf(m);
    final now = DateTime.now();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(UiText.form('版本历史 · {memKey}', 'Version history · {memKey}', {'memKey': m.memKey})),
        content: SizedBox(
          width: 560,
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: versions.length,
            separatorBuilder: (_, __) => Divider(height: 1, color: tc.border),
            itemBuilder: (_, i) {
              final v = versions[i];
              final state = v.supersededBy != null
                  ? UiText.t('已被取代', 'superseded')
                  : v.isExpiredAt(now)
                      ? UiText.t('已过期', 'expired')
                      : UiText.t('当前', 'current');
              return ListTile(
                dense: true,
                title: Text(v.content,
                    style:
                        TextStyle(color: tc.textBody, fontSize: fSmall)),
                subtitle: Text(
                  '${v.updatedAt.toString().substring(0, 19)} · $state',
                  style: TextStyle(color: tc.textSub, fontSize: fMicro),
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(UiText.t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(ThemeColors tc) {
    return Padding(
      padding: const EdgeInsets.all(pStandard),
      child: Column(
        children: [
          Icon(Icons.psychology_outlined, size: 36, color: tc.textMuted),
          const SizedBox(height: 10),
          Text(
            UiText.t('AI 还没记住这台机器的任何事', 'No memories for this host yet'),
            style: TextStyle(
                color: tc.textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            UiText.t(
              '完成一次部署或排障后，AI 会提议沉淀关键事实；你也可以让它用 memory_remember 主动记录。',
              'After a deploy or troubleshooting task the AI will propose facts; '
                  'you can also ask it to record with memory_remember.',
            ),
            textAlign: TextAlign.center,
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
        ],
      ),
    );
  }

  Widget _buildTile(ThemeColors tc, HostMemory m) {
    final now = DateTime.now();
    final expired = m.isExpiredAt(now);
    final needsReview = m.confidence < HostMemoryRules.reviewConfidenceThreshold;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tc.agentCardFill,
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(
          color: needsReview ? tc.warn.withValues(alpha: 0.5) : tc.border,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _badge(tc, m.kind.name, tc.brand),
              const SizedBox(width: 6),
              _badge(tc, _scopeLabel(m), tc.textSub),
              if (needsReview) ...[
                const SizedBox(width: 6),
                _badge(tc, UiText.t('待复核', 'Review'), tc.warn),
              ],
              if (expired) ...[
                const SizedBox(width: 6),
                _badge(tc, UiText.t('已过期', 'Expired'), tc.textMuted),
              ],
              const Spacer(),
              Text(
                _sourceLabel(m),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            m.content,
            style: TextStyle(
              color: expired ? tc.textMuted : tc.textMain,
              fontSize: fBody,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.update, size: 12, color: tc.textMuted),
              const SizedBox(width: 4),
              Text(
                _relative(m.updatedAt),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              ),
              const Spacer(),
              if (expired)
                _action(tc, Icons.restore, UiText.t('恢复', 'Restore'),
                    () => _restore(m))
              else ...[
                if (_versionsOf(m).isNotEmpty)
                  _action(tc, Icons.history, UiText.t('版本', 'Versions'),
                      () => _showVersions(m)),
                if (needsReview)
                  _action(tc, Icons.verified_outlined,
                      UiText.t('复核', 'Verify'), () => _verify(m)),
                if (widget.onPromoteToRule != null)
                  _action(tc, Icons.rule, UiText.t('晋升为规范', 'Promote'),
                      () => widget.onPromoteToRule!(m)),
                _action(tc, Icons.edit_outlined, UiText.t('编辑', 'Edit'),
                    () => _edit(m)),
              ],
              _action(tc, Icons.delete_outline, UiText.t('删除', 'Delete'),
                  () => _delete(m)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _badge(ThemeColors tc, String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(rXSmall),
        ),
        child: Text(
          text,
          style: TextStyle(
              color: color, fontSize: fMicro, fontWeight: FontWeight.w600),
        ),
      );

  Widget _action(
          ThemeColors tc, IconData icon, String label, VoidCallback onTap) =>
      TextButton.icon(
        onPressed: onTap,
        style: TextButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          minimumSize: const Size(0, 28),
        ),
        icon: Icon(icon, size: 13, color: tc.textSub),
        label: Text(label,
            style: TextStyle(color: tc.textSub, fontSize: fMicro)),
      );

  String _scopeLabel(HostMemory m) {
    switch (m.scope) {
      case HostMemoryScope.host:
        return UiText.t('本机', 'host');
      case HostMemoryScope.group:
        return '${UiText.t('分组', 'group')}·${m.scopeId}';
      case HostMemoryScope.global:
        return UiText.t('全局', 'global');
    }
  }

  String _sourceLabel(HostMemory m) {
    switch (m.source) {
      case HostMemorySource.agent:
        return UiText.t('AI 记录', 'by AI');
      case HostMemorySource.task:
        return UiText.t('任务沉淀', 'from task');
      case HostMemorySource.user:
        return UiText.t('手动添加', 'manual');
      case HostMemorySource.import:
        return UiText.t('导入', 'imported');
    }
  }

  static String _relative(DateTime t) {
    final diff = DateTime.now().difference(t);
    if (diff.inMinutes < 1) return UiText.t('刚刚', 'just now');
    if (diff.inHours < 1) return '${diff.inMinutes}m';
    if (diff.inDays < 1) return '${diff.inHours}h';
    return '${diff.inDays}d';
  }
}