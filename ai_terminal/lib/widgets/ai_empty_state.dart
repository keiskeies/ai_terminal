import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import 'brand_mark.dart';

/// AI 面板空态（WP4）：身份说明 + 三个可直接填入输入框的示例任务。
///
/// 原空态只有一句「让 Agent 在主机上干活」，用户不知道第一句话可以说什么。
/// 这里沿用「右键 → 帮我看看」的语义：点示例只把文案填进输入框，**不自动发送**、
/// 不改焦点 —— 填进去用户还能改，比一键发出更符合「先看清再执行」的约定。
///
/// v4 外观：身份图标换成面板头同一枚 `.ai-mark`（22→40 放大版：accent wash 底、
/// accent line 边、方角 2、accent 色星形），不再用卡通狐狸头像 —— 空态是整块
/// 面板里最显眼的位置，狐狸把它拉成了「聊天玩具」，与方案页的工业仪表气质相反。
///
/// 高度自适应：上下分屏时这一屏可能只有 80 多像素高，LayoutBuilder 在高度
/// 不够时退化为可滚动，而不是溢出报错（原实现已有同样的保护，迁移时保留）。
class AiEmptyState extends StatelessWidget {
  /// 示例任务文案（已按当前 locale 本地化），点击后通过 [onExampleTap] 回传。
  final List<String> examples;

  /// 用户点中某个示例；调用方负责把文案放进对应 tab 的输入框（R3：按 tab 寻址）。
  final ValueChanged<String> onExampleTap;

  /// 内容区左右内边距：与消息列表和底栏的 14 同一列（v4 `.ai-body` 水平 14、
  /// `.dock` 左右 14），比原来 20 更宽，让 320px 面板里示例 chip 有更多横向
  /// 空间少折一行。
  static const double _kHPadding = 14;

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
      // 垂直 10 与消息区、终端、坞的上下留白同档（10），水平仍是内容列 14。
      padding:
          const EdgeInsets.symmetric(horizontal: _kHPadding, vertical: 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: tc.accentBg,
              borderRadius: BorderRadius.circular(rXSmall),
              border: Border.all(color: tc.okLine),
            ),
            // v4 静态星标：与面板头 `.ai-mark` 同源、放大到 40 的版本。
            // 静态绘制，不产生常驻重绘（原狐狸头像进场要眨眼，空会话长期挂载
            // 时会持续按刷新率重绘前几秒）。
            child: SparkGlyph(size: 20, color: tc.accent),
          ),
          const SizedBox(height: 12),
          Text(
            UiText.t('让 Agent 在这台主机上干活', 'Let the agent work on this host'),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: fSmall,
              color: tc.textMain,
              fontWeight: FontWeight.w600,
              letterSpacing: fSmall * kTrackingTitle,
            ),
          ),
          const SizedBox(height: 6),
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
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: _kChipGap,
              runSpacing: _kChipGap,
              children: [
                for (final example in examples)
                  // 对齐 v4 `.chip`：**透明底** + line 边 + t3 字。原先走
                  // theme.chipTheme 的 s4（surface）实心底，三块亮灰板并排
                  // 浮在空态中央，比标题和输入框还抢眼。仍用 ActionChip
                  // 保留键盘可达与焦点态；shrinkWrap 防止默认的 48px 命中区
                  // 把三行 chip 撑到 144px，在 80px 视口里只剩滚动。
                  ActionChip(
                    label: Text(example, textAlign: TextAlign.center),
                    labelStyle: TextStyle(
                      color: tc.textSub,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w500,
                    ),
                    backgroundColor: Colors.transparent,
                    side: BorderSide(color: tc.border),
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
              fontSize: fMicro,
              color: tc.textSub,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              letterSpacing: fMicro * kTrackingCaption,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        line,
      ],
    );
  }
}
