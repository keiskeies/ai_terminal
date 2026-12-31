import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/l10n_holder.dart';
import '../core/theme_colors.dart';

// ============================================================================
// v4「工业仪表」共享件库（docs/ui-instrument-v4-design.md §3）
// 状态徽标 / 刻度进度条 / 窗口底读数条 / 蒙层 / 网格 / 字段 / 分段器。
// 只读 ThemeColors，不内置色值；每个数值都具名并附设计依据。
// 各界面只调用不重写。
// ============================================================================

/// 仪表状态（v4 状态语法：颜色是信号不是墙纸）。
///   done       ok    完成/已执行
///   running    run   正在发生（全站唯一允许持续动画的状态）
///   waiting    warn  等待你决定（确认/审批）
///   blocked    err   失败/拦截
///   rolledBack warn  已回滚（可撤销的完成，提示回看）
///   connected  ok    在线/已连接
///   untested   idle  未验证（t3 中性灰）
enum InstrumentState {
  done,
  running,
  waiting,
  blocked,
  rolledBack,
  connected,
  untested,
}

/// 进度条语义态。
enum InstrumentProgressState {
  running,
  done,
  waiting,
  error,

  /// 未开始/空闲：只显示轨道与刻度。
  idle,
}

/// 读数条单项的语气：普通静态读数 / 正在运行（run 底）/ 完成在线（绿方点）/
/// 等待决定（warn 底，如等待确认）。
enum StatusBarTone { normal, run, ok, warn }

// ---------------------------------------------------------------------------
// 尺寸与节奏常量（设计依据见各行）
// ---------------------------------------------------------------------------

/// 徽标高度 22：能装下 11px 字 + 上下各 4px 内边距 + 1px 边框；dense 20 用于表格行。
const double kBadgeHeight = 22.0;
const double kBadgeHeightDense = 20.0;

/// 徽标图标 12px：与 11px 字同高，不压过文字。
const double kBadgeIconSize = 12.0;

/// 徽标内图标与文字间距 6：11px 字旁 1/2 字宽，紧凑但不粘连。
const double kBadgeGap = 6.0;

/// 运行态旋转环周期 0.9s：比 1s 节拍略快，读作"在转"，不与心跳时钟对齐造成停顿感。
const Duration kSpinnerPeriod = Duration(milliseconds: 900);

/// 进度条高 4：2 倍基础线宽，刻度 1px 竖线仍可分辨。
const double kProgressBarHeight = 4.0;

/// 刻度间距 24px：与页面 24px 坐标纸网格同源，刻度线正好落在网格线上。
const double kProgressTickSpacing = 24.0;

/// 进度扫光周期 1.6s：慢于 spinner，读作"流量在走"而不是"在等"。
const Duration kSweepPeriod = Duration(milliseconds: 1600);

/// 扫光带宽占轨道的 62%：足够覆盖大部分轨道，两端仍留出流动空间。
const double kSweepBandFraction = 0.62;

/// 刻度线透明度 55%：压在轨道 s3 上能看见，但不抢填充条。
const double kProgressTickOpacity = 0.55;

/// 读数条高 24：mono 10 + 上下 7；窗口底部的固定"仪表边"。
const double kStatusBarHeight = 24.0;

/// 读数条项水平内边距 11：读数与分隔线之间留 1 个字宽。
const double kStatusBarItemPadding = 11.0;

/// 读数条外侧内边距 4：让首个读数不贴窗口边。
const double kStatusBarOuterPadding = 4.0;

/// 读数条小字字距 0.03em：mono 10 在密集读数里略放开，避免粘连。
const double kStatusBarTracking = 0.03;

/// 读数条 LED 方点 5×5：边长 5 在 10px 字旁仍可辨认"亮/灭"两态。
const double kStatusLedSize = 5.0;

/// 读数主体（粗体）与尾注（细体）之间的固定空隙：方案页 `</b> · 高` 里
/// 粗体之后是一个普通空格加中点，这里直接把空隙做成定宽，中点由尾注自带。
const double kStatusBarSuffixGap = 5.0;

/// 读数条以下宽度隐藏（手机）：< 720 时读数装不下，宁可不显示也不截断语义。
const double kStatusBarMinWidth = 720.0;

/// 坐标纸主网格 24px；次级网格 48px（每 2 格一条，更淡）。
const double kGridMinor = 24.0;
const double kGridMajor = 48.0;

/// 网格线宽 1px。
const double kGridLineWidth = 1.0;

/// 扫描线：每 4px 一条 1px 横纹，透明灰度 0.14（设计稿 repeating-linear-gradient 口径）。
const double kScanlinePeriod = 4.0;
const double kScanlineThickness = 1.0;
const double kScanlineAlpha = 0.14;

/// 软蒙层透明度系数：soft 变体为常规蒙层的 0.64 倍（.42/.66），用于抽屉侧蒙层。
const double kScrimSoftFactor = 0.64;

/// 字段高度：桌面 32 / 移动 40（触控目标下限）。
const double kFieldHeightDesktop = 32.0;
const double kFieldHeightMobile = 40.0;

/// 开关：轨 32×18 方角 2；滑块 12×12 圆角 1；内边距 3。
const double kSwitchWidth = 32.0;
const double kSwitchHeight = 18.0;
const double kSwitchThumb = 12.0;
const double kSwitchThumbRadius = 1.0;
const double kSwitchInset = 3.0;

/// 分段器：项高 22 圆角 1，mono 11；外框内边距 2。
const double kSegmentHeight = 22.0;
const double kSegmentPadding = 2.0;
const double kSegmentRadius = 1.0;

/// 小号大写下标签字距 0.09em（状态徽标/分组标题/KPI kicker 共用，设计稿统一口径）。
/// em 比值：组合时乘字号（`fMini * kTrackingLabel`），不要直接当像素值用（见 [kTrackingTitle]）。
const double kTrackingLabel = 0.09;

// ---------------------------------------------------------------------------
// 状态语义色解析（单一真源：徽标 / 进度条 / 读数条都从这里取色）
// ---------------------------------------------------------------------------

Color _stateColor(ThemeColors tc, InstrumentState state) {
  switch (state) {
    case InstrumentState.done:
    case InstrumentState.connected:
      return tc.ok;
    case InstrumentState.running:
      return tc.run;
    case InstrumentState.waiting:
    case InstrumentState.rolledBack:
      return tc.warn;
    case InstrumentState.blocked:
      return tc.error;
    case InstrumentState.untested:
      return tc.textSub;
  }
}

Color _stateLine(ThemeColors tc, InstrumentState state) {
  switch (state) {
    case InstrumentState.done:
    case InstrumentState.connected:
      return tc.okLine;
    case InstrumentState.running:
      return tc.runLine;
    case InstrumentState.waiting:
    case InstrumentState.rolledBack:
      return tc.warnLine;
    case InstrumentState.blocked:
      return tc.errorLine;
    case InstrumentState.untested:
      return tc.borderHover;
  }
}

Color _stateWash(ThemeColors tc, InstrumentState state) {
  switch (state) {
    case InstrumentState.done:
    case InstrumentState.connected:
      return tc.okBg;
    case InstrumentState.running:
      return tc.runBg;
    case InstrumentState.waiting:
    case InstrumentState.rolledBack:
      return tc.warnBg;
    case InstrumentState.blocked:
      return tc.errorBg;
    case InstrumentState.untested:
      return Colors.transparent;
  }
}

IconData _stateIcon(InstrumentState state) {
  switch (state) {
    case InstrumentState.done:
      return Icons.check;
    case InstrumentState.running:
      return Icons.autorenew;
    case InstrumentState.waiting:
      return Icons.hourglass_empty;
    case InstrumentState.blocked:
      return Icons.block;
    case InstrumentState.rolledBack:
      return Icons.undo;
    case InstrumentState.connected:
      return Icons.link;
    case InstrumentState.untested:
      return Icons.remove;
  }
}

/// 状态的默认文案：全部走现有本地化键，不写死中英文。
String instrumentStateLabel(InstrumentState state) {
  final l = L10n.str;
  switch (state) {
    case InstrumentState.done:
      return l.auditLogExecuted;
    case InstrumentState.running:
      return l.agentUiExecuting;
    case InstrumentState.waiting:
      return l.agentUiWaitingConfirm;
    case InstrumentState.blocked:
      return l.agentUiBlocked;
    case InstrumentState.rolledBack:
      return l.ut_4e9cdbd7a8;
    case InstrumentState.connected:
      return l.terminalConnected;
    case InstrumentState.untested:
      return l.ut_38b5c6096c;
  }
}

/// 状态徽标：左 2px 语义色竖槽 + wash 底 + 图标 + 文字（颜色不是唯一信号）。
/// 高度 22（dense 20），方角 2；running 态带 0.9s 旋转环，其余状态静止。
class StatusBadge extends StatelessWidget {
  const StatusBadge({
    super.key,
    required this.state,
    this.label,
    this.dense = false,
    this.icon,
  });

  final InstrumentState state;

  /// 覆盖默认文案（例如"成功/失败"）；null 时用 [instrumentStateLabel]。
  final String? label;
  final bool dense;

  /// 覆盖默认图标；null 时按状态取。
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final color = _stateColor(tc, state);
    final text = label ?? instrumentStateLabel(state);
    final height = dense ? kBadgeHeightDense : kBadgeHeight;
    return Semantics(
      label: text,
      container: true,
      child: ExcludeSemantics(
        child: Container(
          height: height,
          decoration: BoxDecoration(
            color: _stateWash(tc, state),
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border(
              left: BorderSide(color: _stateLine(tc, state), width: 2),
            ),
          ),
          padding: EdgeInsets.symmetric(horizontal: dense ? 6 : 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (state == InstrumentState.running)
                _MiniSpinner(color: color, size: kBadgeIconSize)
              else
                Icon(icon ?? _stateIcon(state), size: kBadgeIconSize, color: color),
              const SizedBox(width: kBadgeGap),
              Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: color,
                  fontSize: fMicro,
                  fontWeight: FontWeight.w600,
                  height: 1.1,
                  letterSpacing: fMicro * kStatusBarTracking,
                  fontFamily: kFontFamily,
                  fontFamilyFallback: kFontFallback,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 12px 旋转环：只在 running 态创建 AnimationController，静止态不占 ticker；
/// 遵守 TickerMode（页面不可见时自动暂停）与系统减弱动效（MediaQuery.disableAnimations）。
class _MiniSpinner extends StatefulWidget {
  const _MiniSpinner({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  State<_MiniSpinner> createState() => _MiniSpinnerState();
}

class _MiniSpinnerState extends State<_MiniSpinner>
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
      width: widget.size,
      height: widget.size,
      child: RotationTransition(
        turns: _controller,
        child: CustomPaint(
          painter: _ArcPainter(color: widget.color, strokeWidth: 1.6),
        ),
      ),
    );
  }
}

/// 270° 圆弧（缺口 90°），12px 下比整圆更读得出"在转"。
class _ArcPainter extends CustomPainter {
  const _ArcPainter({required this.color, required this.strokeWidth});

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.butt;
    final rect = Offset.zero & size;
    canvas.drawArc(rect.deflate(strokeWidth / 2), -0.3, 4.712, false, paint);
  }

  @override
  bool shouldRepaint(_ArcPainter old) =>
      old.color != color || old.strokeWidth != strokeWidth;
}

/// 刻度进度条：高 4、圆角 0；轨道 s3 + 每 24px 一道刻度；运行中 run 填充 + 62% 扫光；
/// 完成 100% accent 且扫光停止。`value == null` 且 running = 不确定进度（扫光条）。
class TickedProgressBar extends StatefulWidget {
  const TickedProgressBar({
    super.key,
    required this.value,
    required this.state,
    this.height = kProgressBarHeight,
  });

  /// 0..1；null 表示不确定进度（仅 running 态有效）。
  final double? value;
  final InstrumentProgressState state;
  final double height;

  @override
  State<TickedProgressBar> createState() => _TickedProgressBarState();
}

class _TickedProgressBarState extends State<TickedProgressBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: kSweepPeriod,
  );

  bool get _sweeping => widget.state == InstrumentProgressState.running;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant TickedProgressBar old) {
    super.didUpdateWidget(old);
    _syncTicker();
  }

  void _syncTicker() {
    if (!_sweeping) {
      if (_controller.isAnimating) _controller.stop();
      return;
    }
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      if (_controller.isAnimating) _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Color _fillColor(ThemeColors tc) {
    switch (widget.state) {
      case InstrumentProgressState.done:
        return tc.accent;
      case InstrumentProgressState.running:
        return tc.run;
      case InstrumentProgressState.waiting:
        return tc.warn;
      case InstrumentProgressState.error:
        return tc.error;
      case InstrumentProgressState.idle:
        return tc.borderHover;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final fill = _fillColor(tc);
    final raw = widget.value;
    final double? fraction = widget.state == InstrumentProgressState.done
        ? 1.0
        : raw?.clamp(0.0, 1.0).toDouble();
    return RepaintBoundary(
      child: SizedBox(
        height: widget.height,
        width: double.infinity,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 轨道
            ColoredBox(color: tc.cardElevated),
            // 填充（不确定态不画固定填充，只画扫光）
            if (fraction != null)
              Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: fraction,
                  heightFactor: 1,
                  child: ColoredBox(color: fill),
                ),
              ),
            if (_sweeping) _SweepLayer(controller: _controller, baseColor: fill, highlight: tc.runHi),
            // 刻度：每 24px 一道 1px 竖线（cTick 55%），画在填充之上。
            IgnorePointer(
              child: CustomPaint(
                painter: _TickPainter(
                  spacing: kProgressTickSpacing,
                  color: tc.tick.withValues(alpha: kProgressTickOpacity),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 扫光层：62% 宽的 run→runHi→run 水平渐变带，按 controller 值从左扫到右。
class _SweepLayer extends StatelessWidget {
  const _SweepLayer({
    required this.controller,
    required this.baseColor,
    required this.highlight,
  });

  final AnimationController controller;
  final Color baseColor;
  final Color highlight;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final band = w * kSweepBandFraction;
        return ClipRect(
          child: AnimatedBuilder(
            animation: controller,
            builder: (context, child) {
              // 从 -band 扫到 w：整条带完整穿过轨道。
              final dx = -band + (w + band) * controller.value;
              return Stack(
                children: [
                  Positioned(
                    left: dx,
                    top: 0,
                    bottom: 0,
                    width: band,
                    child: child!,
                  ),
                ],
              );
            },
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    baseColor.withValues(alpha: 0),
                    highlight.withValues(alpha: 0.9),
                    baseColor.withValues(alpha: 0),
                  ],
                  stops: const [0.0, 0.5, 1.0],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _TickPainter extends CustomPainter {
  const _TickPainter({required this.spacing, required this.color});

  final double spacing;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (spacing <= 0) return;
    final paint = Paint()..color = color..strokeWidth = 1;
    for (double x = spacing; x < size.width; x += spacing) {
      // 对齐到设备像素，避免 1px 线发虚。
      final px = x.floorToDouble() + 0.5;
      canvas.drawLine(Offset(px, 0), Offset(px, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(_TickPainter old) =>
      old.spacing != spacing || old.color != color;
}

/// 窗口底读数条单项。
class StatusBarItem {
  const StatusBarItem({
    this.label,
    required this.value,
    this.suffix,
    this.icon,
    this.tone = StatusBarTone.normal,
  });

  /// 读数名（如 SSH / 终端 / Agent）；null 时只显示 [value]（图标 + 读数）。
  final String? label;

  /// 读数主体（粗体，t1 色）。
  final String value;

  /// 读数尾注（细体，t4 色），如模型档位 `· 高` 或 SSH 的 `user@host:port`——
  /// 设计稿 `.statusbar` 里 `<b>模型名</b> · 高` / `<b>SSH 已连接</b> root@…`
  /// 的粗体只包住开头那段，尾注与主体之间固定留 5px 空隙（不再靠前导空格，
  /// 等宽字体里空格 + `·` 的步进让空隙忽宽忽窄）。
  final String? suffix;
  final IconData? icon;
  final StatusBarTone tone;
}

/// 窗口底 24px 读数条（§3.3）：底 inset、上边线 line，mono 10 字距 .03 tabular。
///
/// 整条横贯窗口全宽：左侧项（连接 / shell / 终端尺寸）左对齐，右侧项（Agent 进度 /
/// 模型 / tokens）被弹性空白推到最右——设计稿 `.statusbar .sp{flex:1}`。
/// 只有左侧项时留空即可。宽度不足时先从最右侧项开始整项舍弃（不截断单字、不挤成
/// 重叠），全部左侧项都放不下才整条隐藏。手机（< 720）整条隐藏。
class InstrumentStatusBar extends StatelessWidget {
  const InstrumentStatusBar({
    super.key,
    required this.items,
    this.trailingItems = const [],
  });

  final List<StatusBarItem> items;
  final List<StatusBarItem> trailingItems;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    if (items.isEmpty && trailingItems.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < kStatusBarMinWidth) {
          return const SizedBox.shrink();
        }
        // 形成闭合的单个读数项（底色 / 右侧分隔线 / 内边距 / LED 或图标 + label + value）。
        Widget buildItem(StatusBarItem item, {required bool hasDivider}) {
          final tone = item.tone;
          final bg = tone == StatusBarTone.run
              ? tc.runBg
              : tone == StatusBarTone.warn
                  ? tc.warnBg
                  : Colors.transparent;
          final fg = tone == StatusBarTone.run
              ? tc.run
              : tone == StatusBarTone.warn
                  ? tc.warn
                  : tc.textMuted;
          return Container(
            decoration: BoxDecoration(
              color: bg,
              border: hasDivider
                  ? Border(right: BorderSide(color: tc.hairline, width: 1))
                  : null,
            ),
            padding: const EdgeInsets.symmetric(
                horizontal: kStatusBarItemPadding),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (tone == StatusBarTone.ok)
                  Container(
                    width: kStatusLedSize,
                    height: kStatusLedSize,
                    margin: const EdgeInsets.only(right: 6),
                    decoration: BoxDecoration(
                        color: tc.ok, shape: BoxShape.rectangle),
                  )
                else if (tone == StatusBarTone.normal && item.icon != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 5),
                    child: Icon(item.icon, size: fMini + 2, color: fg),
                  )
                else if (tone == StatusBarTone.run)
                  Container(
                    width: kStatusLedSize,
                    height: kStatusLedSize,
                    margin: const EdgeInsets.only(right: 6),
                    decoration: BoxDecoration(
                        color: tc.run, shape: BoxShape.rectangle),
                  )
                else if (tone == StatusBarTone.warn)
                  Container(
                    width: kStatusLedSize,
                    height: kStatusLedSize,
                    margin: const EdgeInsets.only(right: 6),
                    decoration: BoxDecoration(
                        color: tc.warn, shape: BoxShape.rectangle),
                  ),
                if (item.label != null) ...[
                  Text(
                    item.label!,
                    style: _style(tc, fg),
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  item.value,
                  style: _style(
                      tc,
                      tone == StatusBarTone.run
                          ? tc.run
                          : tone == StatusBarTone.warn
                              ? tc.warn
                              : tc.textMain,
                      bold: true),
                ),
                if (item.suffix != null) ...[
                  const SizedBox(width: kStatusBarSuffixGap),
                  Text(item.suffix!, style: _style(tc, fg)),
                ],
              ],
            ),
          );
        }

        // 每项单独量宽（与 buildItem 的组成一一对应：LED/图标 + label + 6 + value + 左右内边距）。
        final scaler = MediaQuery.textScalerOf(context);
        double textWidth(String s, {bool bold = false}) {
          final tp = TextPainter(
            textDirection: TextDirection.ltr,
            maxLines: 1,
            textScaler: scaler,
            text: TextSpan(text: s, style: _style(tc, tc.textBody, bold: bold)),
          )..layout();
          final w = tp.width;
          tp.dispose();
          return w;
        }

        double measure(StatusBarItem item) {
          var w = kStatusBarItemPadding * 2;
          if (item.tone != StatusBarTone.normal) {
            w += kStatusLedSize + 6;
          } else if (item.icon != null) {
            w += fMini + 2 + 5;
          }
          if (item.label != null) {
            w += textWidth(item.label!) + 6;
          }
          w += textWidth(item.value, bold: true);
          if (item.suffix != null) {
            w += kStatusBarSuffixGap + textWidth(item.suffix!);
          }
          return w;
        }

        // 宽不足时先舍弃右侧项（从最末项往左），再舍弃左侧项（从最末项往左）；
        // 两头都剩不下任何一项才整条隐藏。
        final budget = constraints.maxWidth - kStatusBarOuterPadding * 2;
        var leading = List<StatusBarItem>.of(items);
        var trailing = List<StatusBarItem>.of(trailingItems);
        var used = 0.0;
        final widths = <double>[];
        for (final it in [...leading, ...trailing]) {
          final w = measure(it);
          widths.add(w);
          used += w;
        }
        int leadCount = leading.length;
        int trailCount = trailing.length;
        while (used > budget && trailCount > 0) {
          trailCount--;
          used -= widths[leadCount + trailCount];
        }
        while (used > budget && leadCount > 0) {
          leadCount--;
          used -= widths[leadCount];
        }
        if (leadCount == 0 && trailCount == 0) return const SizedBox.shrink();
        leading = leading.sublist(0, leadCount);
        trailing = trailing.sublist(0, trailCount);

        final children = <Widget>[];
        for (var i = 0; i < leading.length; i++) {
          children.add(buildItem(leading[i],
              hasDivider: i != leading.length - 1 || trailing.isNotEmpty));
        }
        if (trailing.isNotEmpty) {
          children.add(const Spacer());
          for (var i = 0; i < trailing.length; i++) {
            children.add(buildItem(trailing[i],
                hasDivider: i != trailing.length - 1));
          }
        }
        return Container(
          width: double.infinity,
          height: kStatusBarHeight,
          decoration: BoxDecoration(
            color: tc.terminalBg,
            border: Border(top: BorderSide(color: tc.border, width: 1)),
          ),
          padding: const EdgeInsets.symmetric(
              horizontal: kStatusBarOuterPadding),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        );
      },
    );
  }

  TextStyle _style(ThemeColors tc, Color color, {bool bold = false}) => TextStyle(
        color: color,
        fontSize: fMini,
        height: 1.2,
        letterSpacing: fMini * kStatusBarTracking,
        fontFamily: kMonoFontFamily,
        fontFamilyFallback: kMonoFontFallback,
        fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
        fontFeatures: kTabularFigures,
      );
}

/// 弹层蒙层：底色 [ThemeColors.scrim]（66%）+ 1px 每 4px 的横向扫描线（黑 14%）。
/// `soft` 变体减少底色不透明度（用于抽屉侧蒙层，不压过内容）。
class InstrumentScrim extends StatelessWidget {
  const InstrumentScrim({super.key, this.soft = false, this.child});

  final bool soft;

  /// 若提供则蒙层作为背景，子级绘制在蒙层之上（例如弹窗内容）。
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final base = soft
        ? tc.scrim.withValues(alpha: tc.scrim.a * kScrimSoftFactor)
        : tc.scrim;
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: base),
        IgnorePointer(
          child: CustomPaint(painter: _ScanlinePainter()),
        ),
        if (child != null) child!,
      ],
    );
  }
}

class _ScanlinePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black.withValues(alpha: kScanlineAlpha)
      ..strokeWidth = kScanlineThickness;
    for (double y = 0; y < size.height; y += kScanlinePeriod) {
      final py = y.floorToDouble() + 0.5;
      canvas.drawLine(Offset(0, py), Offset(size.width, py), paint);
    }
  }

  @override
  bool shouldRepaint(_ScanlinePainter oldDelegate) => false;
}

/// 坐标纸网格底：默认 24px 细网格（tc.grid）；`major` 为 true 时画 48px 更淡网格
/// （tc.grid 50%，用于窗口主体底，不与内容卡片内混用）。
class GridBackground extends StatelessWidget {
  const GridBackground({
    super.key,
    required this.child,
    this.major = false,
    this.strong = false,
  });

  final Widget child;

  /// true = 48px 主网格（更淡/更疏）；false = 24px 细网格。
  final bool major;

  /// true = 使用 tc.gridStrong（10%/6.5%）加强版，用于需要更明确坐标感的空态。
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final color = strong
        ? tc.gridStrong
        : (major ? tc.grid.withValues(alpha: tc.grid.a * 0.5) : tc.grid);
    return CustomPaint(
      painter: _GridPainter(
        spacing: major ? kGridMajor : kGridMinor,
        color: color,
      ),
      child: child,
    );
  }
}

class _GridPainter extends CustomPainter {
  const _GridPainter({required this.spacing, required this.color});

  final double spacing;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (spacing <= 0 || color.a == 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = kGridLineWidth;
    for (double x = 0.5; x < size.width; x += spacing) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0.5; y < size.height; y += spacing) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(_GridPainter old) =>
      old.spacing != spacing || old.color != color;
}

/// 仪表字段：canvas 底、1px line、方角 2；聚焦边框 run + 1px 外环 runLine；
/// 错误边框 error。高度 32（桌面）/ 40（移动，≥ 触控下限）。
/// 用法：作为输入控件的外层容器（内部 TextField 用无边框 InputDecoration，
/// 或直接用 `Theme.of(context).inputDecorationTheme` 的 canvas 底口径）。
class InstrumentField extends StatefulWidget {
  const InstrumentField({
    super.key,
    required this.child,
    this.hasError = false,
    this.enabled = true,
    this.height,
    this.padding = const EdgeInsets.symmetric(horizontal: 12),
    this.focusNode,
    this.autofocus = false,
  });

  final Widget child;
  final bool hasError;
  final bool enabled;

  /// null = 按屏幕宽度取 32（≥ 600）/ 40（< 600）。
  final double? height;
  final EdgeInsetsGeometry padding;

  /// 传入后由字段自己监听焦点来画聚焦环（不再依赖内部 Focus 包裹）。
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  State<InstrumentField> createState() => _InstrumentFieldState();
}

class _InstrumentFieldState extends State<InstrumentField> {
  FocusNode? _internal;
  FocusNode get _node => widget.focusNode ?? (_internal ??= FocusNode());
  bool _hasFocus = false;

  @override
  void initState() {
    super.initState();
    _node.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(covariant InstrumentField old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _internal)?.removeListener(_onFocus);
      _internal?.dispose();
      _internal = null;
      _node.addListener(_onFocus);
    }
  }

  void _onFocus() {
    final f = _node.hasFocus;
    if (f != _hasFocus && mounted) setState(() => _hasFocus = f);
  }

  @override
  void dispose() {
    _node.removeListener(_onFocus);
    _internal?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final focusNode = widget.focusNode;
    final focused = focusNode != null ? focusNode.hasFocus : _hasFocus;
    final mobile = MediaQuery.sizeOf(context).width < 600;
    final h = widget.height ??
        (mobile ? kFieldHeightMobile : kFieldHeightDesktop);
    final border = !widget.enabled
        ? tc.hairline
        : (widget.hasError ? tc.error : (focused ? tc.run : tc.border));
    final outerRing = !widget.enabled
        ? null
        : (widget.hasError
            ? tc.errorLine
            : (focused ? tc.runLine : null));
    return AnimatedContainer(
      duration: animFast,
      height: h,
      alignment: Alignment.centerLeft,
      padding: widget.padding,
      decoration: BoxDecoration(
        color: tc.inputFill,
        borderRadius: BorderRadius.circular(rInput),
        border: Border.all(color: border, width: 1),
        // 外环：1px 不占布局（boxShadow spread），从边框外侧再强调一档。
        boxShadow: outerRing == null
            ? null
            : [BoxShadow(color: outerRing, spreadRadius: 1, blurRadius: 0)],
      ),
      child: widget.focusNode != null
          ? widget.child
          : Focus(
              focusNode: _node,
              autofocus: widget.autofocus,
              canRequestFocus: false,
              skipTraversal: true,
              child: widget.child,
            ),
    );
  }
}

/// 仪表开关：32×18 方角 2，轨道 s3，滑块 12×12 圆角 1 t4；on：轨 accent、滑块 onAccent。
/// 与主题里 `switchTheme` 同一套颜色口径；本组件供需要紧凑方角外观的界面直接使用
/// （Material `Switch` 尺寸不可通过主题改小）。
class InstrumentSwitch extends StatelessWidget {
  const InstrumentSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final enabled = onChanged != null;
    final rect = BorderRadius.circular(rXSmall);
    final body = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? () => onChanged!(!value) : null,
        child: AnimatedContainer(
          duration: animFast,
          width: kSwitchWidth,
          height: kSwitchHeight,
          padding: const EdgeInsets.all(kSwitchInset),
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          decoration: BoxDecoration(
            color: value
                ? (enabled ? tc.accent : tc.accent.withValues(alpha: 0.4))
                : tc.cardElevated,
            borderRadius: rect,
            border: Border.all(
              color: value ? Colors.transparent : tc.border,
              width: 1,
            ),
          ),
          child: AnimatedContainer(
            duration: animFast,
            width: kSwitchThumb,
            height: kSwitchThumb,
            decoration: BoxDecoration(
              color: value ? tc.onAccent : tc.textMuted,
              borderRadius: BorderRadius.circular(kSwitchThumbRadius),
            ),
          ),
        ),
      ),
    );
    final labelled = semanticLabel == null
        ? body
        : Semantics(
            label: semanticLabel,
            toggled: value,
            child: ExcludeSemantics(child: body),
          );
    // 触控目标：视觉 32×18，外层扩到 40 高以保证移动端 ≥ 40dp（横向不撑破行）。
    return SizedBox(
      height: kFieldHeightMobile,
      child: Align(alignment: Alignment.center, child: labelled),
    );
  }
}

/// 分段器单项数据。
class InstrumentSegment<T> {
  const InstrumentSegment({required this.value, required this.label, this.icon});

  final T value;
  final String label;
  final IconData? icon;
}

/// 分段器：外框 canvas 底 1px line 圆角 2 padding 2；项高 22 圆角 1 mono 11；
/// 选中 s4 + t1，未选中 t3。
class InstrumentSegmented<T> extends StatelessWidget {
  const InstrumentSegmented({
    super.key,
    required this.segments,
    required this.selected,
    required this.onChanged,
  });

  final List<InstrumentSegment<T>> segments;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Container(
      padding: const EdgeInsets.all(kSegmentPadding),
      decoration: BoxDecoration(
        color: tc.bg,
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(color: tc.border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final seg in segments)
            Semantics(
              button: true,
              selected: seg.value == selected,
              label: seg.label,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onChanged(seg.value),
                child: AnimatedContainer(
                  duration: animFast,
                  height: kSegmentHeight,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: seg.value == selected ? tc.surface : Colors.transparent,
                    borderRadius: BorderRadius.circular(kSegmentRadius),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (seg.icon != null)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Icon(seg.icon,
                              size: kBadgeIconSize,
                              color: seg.value == selected ? tc.textMain : tc.textSub),
                        ),
                      Text(
                        seg.label,
                        style: TextStyle(
                          color: seg.value == selected ? tc.textMain : tc.textSub,
                          fontSize: fMicro,
                          height: 1.1,
                          fontWeight: seg.value == selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
