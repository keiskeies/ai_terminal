import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import 'ai_fox_avatar.dart';

/// AI 面板空态（WP4）：身份说明 + 三个可直接填入输入框的示例任务。
///
/// 原空态只有一句「让 Agent 在主机上干活」，用户不知道第一句话可以说什么。
/// 这里沿用「右键 → 帮我看看」的语义：点示例只把文案填进输入框，**不自动发送**、
/// 不改焦点 —— 填进去用户还能改，比一键发出更符合「先看清再执行」的约定。
///
/// 高度自适应：上下分屏时这一屏可能只有 80 多像素高，LayoutBuilder 在高度
/// 不够时退化为可滚动，而不是溢出报错（原实现已有同样的保护，迁移时保留）。
class AiEmptyState extends StatelessWidget {
  /// 示例任务文案（已按当前 locale 本地化），点击后通过 [onExampleTap] 回传。
  final List<String> examples;

  /// 用户点中某个示例；调用方负责把文案放进对应 tab 的输入框（R3：按 tab 寻址）。
  final ValueChanged<String> onExampleTap;

  /// 内容区左右内边距：与消息列表的 12 和底栏的 12 对齐，比原来 20 更宽，
  /// 让 320px 面板里示例 chip 有更多横向空间少折一行。
  static const double _kHPadding = 12;

  /// chip 之间的间距（横向与纵向同一档），取 pXSmall 与最小腰距之间的 6px：
  /// 比 pXSmall(4) 宽松，又比 pSmall(8) 省横向空间，320 宽里三个 chip 少折一行。
  static const double _kChipGap = 6;

  const AiEmptyState({
    super.key,
    required this.examples,
    required this.onExampleTap,
  });

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: _kHPadding, vertical: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: tc.brandBg,
              borderRadius: BorderRadius.circular(rMedium),
              border: Border.all(color: tc.border),
            ),
            // 进场眨 3 次（约 10 秒）就停：空会话引导块会被长期挂在那里，
            // 无限眨眼等于让静止的窗口一直按刷新率重绘。三次足够让人注意
            // 到"它是活的"，之后回落到零帧。
            child: const AiFoxAvatar(size: 22, maxBlinks: 3),
          ),
          const SizedBox(height: 12),
          Text(
            UiText.t('让 Agent 在这台主机上干活', 'Let the agent work on this host'),
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: fSmall,
                color: tc.textBody,
                fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 5),
          Text(
            UiText.t('描述需求，步骤自动执行；危险命令会先征求同意',
                'Describe the task — steps run on their own, risky commands ask first'),
            textAlign: TextAlign.center,
            style:
                TextStyle(fontSize: fMicro, color: tc.textMuted, height: 1.5),
          ),
          if (examples.isNotEmpty) ...[
            const SizedBox(height: 12),
            _buildSectionLabel(tc),
            const SizedBox(height: 6),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: _kChipGap,
              runSpacing: _kChipGap,
              children: [
                for (final example in examples)
                  // ActionChip 走 theme.chipTheme（surface 底、cBorder 边、fMicro
                  // textBody 字），自带键盘可达与焦点态；shrinkWrap 防止默认的
                  // 48px 命中区把三行 chip 撑到 144px，在 80px 视口里只剩滚动。
                  ActionChip(
                    label: Text(example, textAlign: TextAlign.center),
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    onPressed: () => onExampleTap(example),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
    // 上下分屏时这一屏能只有 80 多像素高：Center + 固定高度内容会直接顶出
    // 「BOTTOM OVERFLOWED BY 26 PIXELS」。改成高度够就居中、不够就滚动。
    return LayoutBuilder(
      builder: (context, c) {
        final max = c.maxHeight;
        if (!max.isFinite) return Center(child: content);
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: max),
            child: Center(child: content),
          ),
        );
      },
    );
  }

  /// 小节标题「试试这些」：两侧发丝线，作为可点示例的分组说明。
  Widget _buildSectionLabel(ThemeColors tc) {
    final line = Expanded(child: Divider(color: tc.hairline, height: 1));
    return Row(
      children: [
        line,
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Text(
            UiText.t('试试这些', 'Try one of these'),
            style: TextStyle(
                fontSize: fMicro, color: tc.textSub, fontWeight: FontWeight.w500),
          ),
        ),
        line,
      ],
    );
  }
}
