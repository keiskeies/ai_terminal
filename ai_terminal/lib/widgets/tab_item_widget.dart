import 'package:flutter/material.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../providers/terminal_provider.dart' as tp;
import 'instrument.dart';

/// v4 标签尺寸（源：docs/design/ui-redesign-v4.html）：
/// `.tbar{height:42px}` + `.tab` 满高拉伸，选中态 2px 指示条才能贴住顶栏下边线。
const double _kTabHeight = 42;
const double _kTabMinWidth = 72;
const double _kTabMaxWidth = 160;
const double _kTabHMargin = 2;

/// 设计稿 `.tab{padding:0 8px 0 12px;gap:7px;font-size:11.5px;letter-spacing:.02em}`。
const double _kTabPadLeft = 12;
const double _kTabPadRight = 8;
const double _kTabGap = 7;
const double _kTabFontSize = 11.5;
const double _kTabTracking = 0.02;

/// `.tab.on::after{height:2px;background:var(--run)}`：选中态底部运行指示条。
const double _kTabIndicatorHeight = 2;

/// `.dot{width:6px;height:6px}`：已连接绿点 / 失败红点。
const double _kTabDotSize = 6;

/// `.tab .run-dot{width:10px;height:10px}` + `.spin{width:8px;height:8px;border-width:1.5px}`。
const double _kSpinnerBox = 10;
const double _kSpinnerArc = 8;
const double _kSpinnerStroke = 1.5;

/// 关闭按钮命中区沿用既有 18，图标 10；悬停底取方角 rXSmall（`.tab .x{border-radius:2px}`）。
const double _kCloseSize = 18;
const double _kCloseGlyph = 10;
const double _kCloseGap = 4;

/// 独立的 Tab 项 widget，hover 状态自管理，不触发父页面 rebuild。
///
/// v4 仪表标签：mono 11.5；选中态 s1 底 + 左右 line + 底部 2px run 指示条
/// （AnimatedContainer，110ms）；连接中/运行中用 run 旋转环，已连接绿点，
/// 失败红点。
class TabItemWidget extends StatefulWidget {
  final tp.TerminalTab tab;
  final bool isActive;
  final ThemeColors tc;
  final VoidCallback onTap;
  final VoidCallback onClose;

  /// 该标签的 Agent 是否正在运行：运行中时连接点改用 run 旋转环
  /// （设计稿屏幕 01 的运行中标签）。只在"正在发生"时挂 spinner。
  final bool running;

  const TabItemWidget({
    super.key,
    required this.tab,
    required this.isActive,
    required this.tc,
    required this.onTap,
    required this.onClose,
    this.running = false,
  });

  @override
  State<TabItemWidget> createState() => _TabItemWidgetState();
}

class _TabItemWidgetState extends State<TabItemWidget> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final tab = widget.tab;
    final isActive = widget.isActive;
    final tc = widget.tc;

    final Color bgColor;
    if (isActive) {
      // 设计稿 .tab.on：s1 卡片底 + 左右 1px line，静止时不做任何填充。
      bgColor = tc.card;
    } else if (_isHovered) {
      // 悬停取 s4（与菜单项 .mi.on 同一档）。
      bgColor = tc.surface;
    } else {
      bgColor = Colors.transparent;
    }

    final isConnecting = tab.status == tp.TabStatus.connecting ||
        tab.status == tp.TabStatus.reconnecting;
    final showSpinner = isConnecting || widget.running;

    final Widget leading;
    if (showSpinner) {
      leading = _TabRunSpinner(color: tc.run);
    } else {
      // 蓝只给"正在发生"，绿只给在线，红只给失败/掉线。
      final dotColor =
          tab.status == tp.TabStatus.connected ? tc.ok : tc.error;
      leading = Container(
        width: _kTabDotSize,
        height: _kTabDotSize,
        decoration: BoxDecoration(
          color: dotColor,
          shape: BoxShape.circle,
        ),
      );
    }

    return GestureDetector(
      onTap: widget.onTap,
      child: MouseRegion(
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: AnimatedContainer(
          duration: animFast,
          height: _kTabHeight,
          constraints: const BoxConstraints(
            maxWidth: _kTabMaxWidth,
            minWidth: _kTabMinWidth,
          ),
          margin: const EdgeInsets.symmetric(horizontal: _kTabHMargin),
          decoration: BoxDecoration(
            color: bgColor,
            // v4 方角：标签是顶栏里的满高矩形，靠 s1 底与左右 line 分层。
            borderRadius: BorderRadius.zero,
            border: isActive
                ? Border(
                    left: BorderSide(color: tc.border),
                    right: BorderSide(color: tc.border),
                  )
                : null,
          ),
          child: Stack(
            // 非定位子项（文字行）受高度紧约束拉伸到满高的 Stack 摆放；
            // Stack 默认 topStart 会把 13dp 高的文字行贴在 42dp 栏顶，
            // 标签文字整体上移、和品牌字/右侧按钮不在同一水平中线上（v4 对照）。
            alignment: Alignment.centerLeft,
            children: [
              Padding(
                padding: const EdgeInsets.only(
                  left: _kTabPadLeft,
                  right: _kTabPadRight,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    leading,
                    const SizedBox(width: _kTabGap),
                    Flexible(
                      child: Text(
                        tab.title,
                        style: TextStyle(
                          color: isActive ? tc.textMain : tc.textSub,
                          fontSize: _kTabFontSize,
                          letterSpacing: _kTabFontSize * _kTabTracking,
                          height: 1.1,
                          fontWeight:
                              isActive ? FontWeight.w500 : FontWeight.w400,
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                        ),
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                    ),
                    // 关闭按钮：hover / active 时显示
                    AnimatedOpacity(
                      duration: animFast,
                      opacity: (_isHovered || isActive) ? 1.0 : 0.0,
                      child: GestureDetector(
                        onTap: widget.onClose,
                        child: Container(
                          width: _kCloseSize,
                          height: _kCloseSize,
                          margin: const EdgeInsets.only(left: _kCloseGap),
                          decoration: BoxDecoration(
                            color: _isHovered
                                ? tc.border
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(rXSmall),
                          ),
                          child: Icon(
                            Icons.close,
                            size: _kCloseGlyph,
                            color: isActive ? tc.textSub : tc.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // 选中态底部 2px run 指示条：AnimatedContainer 110ms 淡入淡出。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: AnimatedContainer(
                  duration: animFast,
                  height: _kTabIndicatorHeight,
                  decoration: BoxDecoration(
                    color: isActive ? tc.run : Colors.transparent,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 标签连接点旋转环：只在连接中/运行中挂载，静止态不创建 AnimationController；
/// 跟随 TickerMode 节流，尊重系统减弱动效，dispose 释放。
class _TabRunSpinner extends StatefulWidget {
  const _TabRunSpinner({required this.color});

  final Color color;

  @override
  State<_TabRunSpinner> createState() => _TabRunSpinnerState();
}

class _TabRunSpinnerState extends State<_TabRunSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: kSpinnerPeriod,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: _kSpinnerBox,
      height: _kSpinnerBox,
      child: Center(
        child: RotationTransition(
          turns: _controller,
          child: CustomPaint(
            size: const Size(_kSpinnerArc, _kSpinnerArc),
            painter: _TabSpinnerPainter(
              color: widget.color,
              strokeWidth: _kSpinnerStroke,
            ),
          ),
        ),
      ),
    );
  }
}

/// 270° 圆弧（缺口 90°），8px 下比整圆更读得出"在转"。
class _TabSpinnerPainter extends CustomPainter {
  const _TabSpinnerPainter({required this.color, required this.strokeWidth});

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.butt;
    canvas.drawArc(
        (Offset.zero & size).deflate(strokeWidth / 2), -0.3, 4.712, false, paint);
  }

  @override
  bool shouldRepaint(_TabSpinnerPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strokeWidth != strokeWidth;
}
