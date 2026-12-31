import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/l10n_holder.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/host_memory_candidate.dart';

/// 任务结束后的"待确认记忆"卡片。
///
/// 展示自动抽取的 0-5 条候选；用户可逐条勾选、编辑或丢弃，再批量写入。
/// 与危险命令确认/变更计划不同：它出现在任务**结束之后**，不阻塞任何流程，
/// 因此用卡片（而非阻塞式确认面板）呈现，允许用户稍后再处理。
class MemoryCandidateCard extends StatefulWidget {
  final HostMemoryCandidateBatch batch;

  /// 用户确认写入：回调选中的候选与"是否共享到分组"。
  /// 返回写入条数与被校验拦下的条目原因（用于 SnackBar 告知用户）。
  final Future<HostMemoryCommitResult> Function(
      List<HostMemoryCandidate> selected, bool shareToGroup) onCommit;

  /// 用户忽略整批。
  final VoidCallback onDismiss;

  /// 紧凑态（WP2 底部栈预算）：手机竖屏渲染成 32px 单行 chip
  /// `建议记住：<首条摘要>  +N 项  ✓  ✗`，点正文展开为完整卡片（可逐条勾选、
  /// 编辑、共享到分组）；✓ 直接把默认勾选的全部候选写入，✗ 忽略整批。
  /// 数据与回调语义与非紧凑态完全一致。默认 false = 完整卡片。
  final bool dense;

  const MemoryCandidateCard({
    super.key,
    required this.batch,
    required this.onCommit,
    required this.onDismiss,
    this.dense = false,
  });

  @override
  State<MemoryCandidateCard> createState() => _MemoryCandidateCardState();
}

class _MemoryCandidateCardState extends State<MemoryCandidateCard> {
  /// 单条候选正文在卡片里最多显示几行。
  ///
  /// 依据：卡片挂在底栏的 `Column(mainAxisSize: min)` 里，是非弹性子节点，
  /// 而候选正文上限是 500 字符（`HostMemoryRules.maxContentChars`）。不封顶
  /// 时一条长候选就能把整块顶出屏幕，用户既看不到"写入"按钮也关不掉——
  /// 与这张卡片"放在常驻区以保证手机竖屏可见"的初衷相反。3 行按
  /// `fSmall`(12) × 行高 1.35 ≈ 49px，加标签行与间距约 72px/条。
  /// 截断不影响写入：正文取自 controller，编辑框里看到的是全文。
  static const int _kRowMaxLines = 3;

  /// 候选列表整块的最大高度。
  ///
  /// 依据：候选条数上限是 5（`HostMemoryExtractor.maxAutoExtractedCandidates`）。
  /// 单行批次约 34px/条 → 170px，整块（标题 + 列表 + 共享开关 + 按钮）
  /// 落在真机竖屏聊天视口 140-220px 的同一量级内，默认不出现滚动条；
  /// 每条都顶到 [_kRowMaxLines] 的极端批次（≈360px）改为在块内滚动，
  /// 于是"标题与按钮永远可见、中间可滚"成为这块区域的硬上界。
  static const double _kListMaxHeight = 200;

  /// 紧凑 chip 的总高度（含 1px 上下边框）。取 32：恰好等于 WP2 R-A 的
  /// 「高层阈值」（[kBottomStackTallLayerThreshold]），折叠态不占底栏名额；
  /// 与设计稿「~28」的差值来自 32 是可点击 chip 的最小可用高度（IconButton
  /// 紧凑命中区）与阈值对齐的结果。
  static const double _kDenseHeight = 32;

  /// 紧凑态是否已由用户点开为完整卡片。只影响渲染形态，不动任何选中/编辑状态。
  bool _denseExpanded = false;

  // 非 final：批次在卡片存活期内可能被 provider 就地覆盖（见 didUpdateWidget），
  // 届时必须整体重建这两份与候选一一对应的状态数组。
  late List<bool> _checked;
  late List<TextEditingController> _ctrls;
  final Set<int> _editing = {};
  bool _submitting = false;

  /// 批次级"共享到分组"开关，默认关：一条主机事实默认只属于这台主机，
  /// 只有用户显式打开才写成 group 作用域（否则会泄漏给组内所有主机）。
  bool _shareToGroup = false;

  /// 非空表示宿主主机在有名字的分组里，卡片才显示共享开关。
  String? get _shareGroup {
    final g = widget.batch.group;
    return (g != null && g.isNotEmpty) ? g : null;
  }

  @override
  void initState() {
    super.initState();
    // 先占位再统一重建：_resetBatchState 会先 dispose 旧 controller，
    // 首次调用时列表为空即可。
    _checked = const [];
    _ctrls = const [];
    _resetBatchState();
  }

  /// 按当前批次重建全部逐行状态（勾选 / 编辑框 / 编辑态 / 共享开关）。
  void _resetBatchState() {
    for (final c in _ctrls) {
      c.dispose();
    }
    // 默认全选：候选来自确定性的成功变更，默认预勾选能减少用户的点击。
    // 但仍要求用户看一眼再点"写入"，不是自动落库。
    _checked = List<bool>.filled(widget.batch.candidates.length, true);
    // 每行一个 controller：编辑态与勾选态切换时不会丢光标/丢输入。
    _ctrls = widget.batch.candidates
        .map((c) => TextEditingController(text: c.content))
        .toList();
    _editing.clear();
    _shareToGroup = false;
    _denseExpanded = false;
  }

  @override
  void didUpdateWidget(covariant MemoryCandidateCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // provider 会就地覆盖 pendingMemoryCandidates：批次换掉时必须重建
    // _checked / _ctrls / _editing，否则勾选态与编辑框会串到新批次上
    //（新批次更长时直接 RangeError）。
    if (!_sameBatch(widget.batch, oldWidget.batch)) {
      _resetBatchState();
    }
  }

  /// 同一批次的 rebuild（键盘/流式刷新）必须保留编辑中的状态；不同批次
  /// 必须判定为不同。taskId 是 UUIDv4、每任务唯一；taskId 缺失时按批次
  /// 归属与内容兜底比较。页面侧另有 ValueKey 兜底，这里是双保险。
  static bool _sameBatch(
      HostMemoryCandidateBatch a, HostMemoryCandidateBatch b) {
    if (identical(a, b)) return true;
    if (a.taskId != null || b.taskId != null) return a.taskId == b.taskId;
    return a.hostId == b.hostId &&
        a.group == b.group &&
        a.conversationId == b.conversationId &&
        _sameCandidates(a.candidates, b.candidates);
  }

  static bool _sameCandidates(
      List<HostMemoryCandidate> a, List<HostMemoryCandidate> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i].kind != b[i].kind ||
          a[i].memKey != b[i].memKey ||
          a[i].content != b[i].content ||
          a[i].importance != b[i].importance ||
          a[i].expiresInDays != b[i].expiresInDays) {
        return false;
      }
    }
    return true;
  }

  @override
  void dispose() {
    for (final c in _ctrls) {
      c.dispose();
    }
    super.dispose();
  }

  int get _selectedCount => _checked.where((e) => e).length;

  Future<void> _commit() async {
    if (_submitting || _selectedCount == 0) return;
    setState(() => _submitting = true);
    final selected = <HostMemoryCandidate>[];
    for (var i = 0; i < widget.batch.candidates.length; i++) {
      // 防御：状态数组与批次长度不一致（批次更新路径未走 didUpdateWidget
      // 之类的异常情形）时停在这里，而不是对旧索引抛 RangeError。
      if (i >= _checked.length || i >= _ctrls.length) break;
      if (!_checked[i]) continue;
      final base = widget.batch.candidates[i];
      final edited = _ctrls[i].text.trim();
      selected.add(edited == base.content
          ? base
          : HostMemoryCandidate(
              kind: base.kind,
              memKey: base.memKey,
              content: edited,
              importance: base.importance,
              expiresInDays: base.expiresInDays,
            ));
    }
    // await 期间 provider 会清空批次并让本卡片卸装，context 随之失效，
    // 所以必须在 await 前取 messenger，被拦条目才能反馈给用户。
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final result = await widget.onCommit(selected, _shareToGroup);
      final reasons = result.droppedReasons;
      // 注意不能用 mounted 判断：provider 落库后会立刻清空批次并卸载本卡片，
      // 这里 mounted 多半已是 false；messenger 是祖先级（App 级）的，
      // 它还在就意味着用户仍在应用里，提示应当照常弹出。
      if (reasons.isNotEmpty && messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(
          content: Text(
            UiText.form(
              '已写入 {written} 条；{count} 条未写入：{reasonsText}',
              'Saved {written}; {count} rejected: {reasonsText}',
              {
                'written': result.written,
                'count': reasons.length,
                'reasonsText': UiText.zh ? reasons.join('；') : reasons.join('; '),
              },
            ),
          ),
        ));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final candidates = widget.batch.candidates;
    if (widget.dense && !_denseExpanded && candidates.isNotEmpty) {
      return _buildDenseChip(tc, candidates);
    }
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: pStandard, vertical: pSmall),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tc.agentCardFill,
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: tc.runLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.psychology_outlined, size: 16, color: tc.run),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  UiText.t('要不要记住这些？', 'Remember these?'),
                  style: TextStyle(
                      color: tc.textMain,
                      fontSize: fBody,
                      fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            UiText.t(
              '来自本次任务的成功操作，AI 建议沉淀为这台主机的长期记忆。',
              'From this task\u2019s successful actions; suggested as long-term host memory.',
            ),
            style: TextStyle(color: tc.textSub, fontSize: fSmall),
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: _kListMaxHeight),
            // ClampingScrollPhysics：内容没超上限时本块根本不滚，超了才滚；
            // 不用 Bouncing 是为了避免桌面端在卡片上滚轮时冒出椭圆光晕。
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < candidates.length; i++)
                    _buildRow(tc, i, candidates[i]),
                ],
              ),
            ),
          ),
          if (_shareGroup != null) ...[
            const SizedBox(height: 4),
            _buildShareToggle(tc, _shareGroup!),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              TextButton(
                onPressed: _submitting ? null : widget.onDismiss,
                child: Text(UiText.t('忽略', 'Dismiss')),
              ),
              const Spacer(),
              TextButton(
                // 一条都没勾时禁用，而不是"点了没反应"：静默 no-op 会被当成按钮坏了。
                onPressed: _submitting || _selectedCount == 0 ? null : _commit,
                child: _submitting
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(UiText.form('写入所选（{selectedCount}）', 'Save selected ({selectedCount})', {'selectedCount': _selectedCount})),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 紧凑态：单行 chip。点击正文区展开为完整卡片；✓ 写入默认勾选的全部候选，
  /// ✗ 忽略整批（与完整卡片默认状态下的「写入所选（N）」「忽略」等价）。
  Widget _buildDenseChip(ThemeColors tc, List<HostMemoryCandidate> candidates) {
    final first = _ctrls.isNotEmpty ? _ctrls.first.text : candidates.first.content;
    final rest = candidates.length - 1;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      height: _kDenseHeight,
      decoration: BoxDecoration(
        // 与完整卡片同一边框（runLine），填充透明；颜色只提示「待确认建议」。
        color: tc.agentCardFill,
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: tc.runLine),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: () => setState(() => _denseExpanded = true),
              child: Padding(
                padding: const EdgeInsets.only(left: 10, right: 4),
                child: Row(
                  children: [
                    Icon(Icons.psychology_outlined, size: 14, color: tc.run),
                    const SizedBox(width: 5),
                    Text(
                      UiText.t('建议记住：', 'Remember:'),
                      style: TextStyle(
                        color: tc.run,
                        fontSize: fMicro,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Expanded(
                      child: Text(
                        first,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tc.textMain,
                          fontSize: fSmall,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (rest > 0) ...[
                      const SizedBox(width: 6),
                      Text(
                        L10n.str.ut_63f8cd8765(rest),
                        style: TextStyle(color: tc.textSub, fontSize: fMicro),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          _denseButton(
            tooltip: UiText.form('写入所选（{length}）', 'Save selected ({length})', {'length': candidates.length}),
            color: tc.run,
            icon: Icons.check,
            busy: _submitting,
            onTap: _submitting ? null : _commit,
          ),
          _denseButton(
            tooltip: UiText.t('忽略', 'Dismiss'),
            color: tc.textSub,
            icon: Icons.close,
            onTap: _submitting ? null : widget.onDismiss,
          ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }

  /// 紧凑态的 ✓/✗ 按钮：32 高贴满 chip，宽度 36 保证手指可点（图标 16）。
  Widget _denseButton({
    required String tooltip,
    required Color color,
    required IconData icon,
    required VoidCallback? onTap,
    bool busy = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        onPressed: onTap,
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints.tightFor(width: 36, height: _kDenseHeight),
        icon: busy
            ? SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.5, color: color),
              )
            : Icon(icon, size: 16, color: color),
      ),
    );
  }

  /// 批次级共享开关：只在主机属于非空分组时出现，默认关闭。
  /// 打开后本批所选条目写成 group 作用域（组内所有主机可见），
  /// 关闭则保持 host 作用域（只属于这台主机）。
  Widget _buildShareToggle(ThemeColors tc, String group) {
    return Row(
      children: [
        Checkbox(
          value: _shareToGroup,
          visualDensity: VisualDensity.compact,
          onChanged: _submitting
              ? null
              : (v) => setState(() => _shareToGroup = v ?? false),
        ),
        Expanded(
          child: Text(
            UiText.form('共享到分组「{group}」（组内所有主机可见；默认只记住这台主机）', 'Share to group "{group}" (visible to every host in the group; off = this host only)', {'group': group}),
            style: TextStyle(color: tc.textSub, fontSize: fSmall, height: 1.35),
          ),
        ),
      ],
    );
  }

  Widget _buildRow(ThemeColors tc, int i, HostMemoryCandidate c) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            value: _checked[i],
            visualDensity: VisualDensity.compact,
            onChanged: _submitting
                ? null
                : (v) => setState(() => _checked[i] = v ?? false),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: tc.runBg,
                        borderRadius: BorderRadius.circular(rXSmall),
                      ),
                      child: Text(
                        c.kind.name,
                        style: TextStyle(
                            color: tc.run,
                            fontSize: fMicro,
                            fontFamily: kMonoFontFamily,
                            fontFamilyFallback: kMonoFontFallback,
                            fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                if (_editing.contains(i))
                  TextField(
                    controller: _ctrls[i],
                    enabled: !_submitting,
                    maxLines: 3,
                    maxLength: 500,
                    style:
                        TextStyle(color: tc.textMain, fontSize: fSmall),
                    decoration: InputDecoration(
                      isDense: true,
                      counterText: '',
                      labelText: UiText.t('修改后写入', 'Edit before saving'),
                    ),
                  )
                else
                  Text(_ctrls[i].text,
                      maxLines: _kRowMaxLines,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: tc.textMain, fontSize: fSmall, height: 1.35)),
              ],
            ),
          ),
          IconButton(
            tooltip: _editing.contains(i)
                ? UiText.t('完成编辑', 'Done editing')
                : UiText.t('编辑', 'Edit'),
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: _submitting
                ? null
                : () => setState(() {
                      if (!_editing.remove(i)) _editing.add(i);
                    }),
            icon: Icon(
              _editing.contains(i) ? Icons.check : Icons.edit_outlined,
              color: tc.textSub,
            ),
          ),
        ],
      ),
    );
  }
}