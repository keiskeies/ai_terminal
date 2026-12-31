import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../models/plan_step.dart';
import '../utils/agent_ui_text.dart';

/// 执行清单：展示模型声明的计划步骤与状态
///
/// 计划只做展示，不代表系统已验证；真实执行证据仍在"过程与证据"里。
class PlanPanel extends StatefulWidget {
  final List<PlanStep> steps;
  final ThemeColors tc;
  final bool? initiallyExpanded;

  /// 当前正在执行的命令（仅运行中传入，展示在第一个进行中步骤下）
  final String? currentCommand;

  /// 展开区限高（像素）。贴底常驻时传入：长计划会把输入框顶出屏幕，
  /// 所以卡内自己滚动、头部固定。null = 不限高（会话流内的历史回看用法）。
  final double? maxHeight;

  /// 是否给「进行中」步骤的图标做呼吸动画。
  ///
  /// 必须传「任务真的在推进」这一状态（thinking / executing），不能拿
  /// 「计划里存在 inProgress 步骤」来推断：计划的步骤状态来自模型某次回答，
  /// 任务暂停 / 取消 / 失败后不会回退，用后者会让图标一直闪下去 ——
  /// 实测空闲时把整个应用钉在刷新率上（32fps、4060Ti 3D 引擎 10%+）。
  ///
  /// 传 false 时图标定格在完全不透明 / 原始尺寸，且不产生任何帧。
  ///
  /// 默认 false 是刻意的"安全侧默认值"：动画要主动开，忘记传的后果是
  /// 「少一个装饰」而不是「整窗永远按刷新率重绘」。新增调用点必须显式
  /// 传当前任务是否真的在推进。
  final bool pulseInProgress;

  /// 外间距由所在布局决定：操作单里统一由模块间距控制，
  /// 贴底/遗留流里保留默认的 8px 下边距。
  final EdgeInsetsGeometry margin;

  /// 贴底栈预算（WP2 R-B）：手机竖屏底部常驻层多，清单初次出现时只留
  /// 一行头部（标题 + 进度 + 当前步 · 步骤名），由用户点击展开。
  ///
  /// 折叠起步时不做「自动展开」：手机上展开一份 7 步清单约 210px，会在
  /// 用户输入途中把输入框顶出可见区；收起行已带当前步标题，信息不丢。
  /// 默认 false = 保持桌面行为（≤8 步自动展开）。
  final bool initiallyCollapsed;

  const PlanPanel({
    super.key,
    required this.steps,
    required this.tc,
    this.initiallyExpanded,
    this.currentCommand,
    this.maxHeight,
    this.pulseInProgress = false,
    this.margin = const EdgeInsets.only(bottom: 8),
    this.initiallyCollapsed = false,
  });

  @override
  State<PlanPanel> createState() => _PlanPanelState();
}

class _PlanPanelState extends State<PlanPanel> {
  static const _collapsedLimit = 12;

  late bool _expanded = widget.initiallyCollapsed
      ? false
      : (widget.initiallyExpanded ?? widget.steps.length <= 8);
  bool _showAll = false;

  @override
  void didUpdateWidget(covariant PlanPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.steps.length != widget.steps.length &&
        widget.initiallyExpanded == null &&
        !widget.initiallyCollapsed) {
      // 计划首次出现/增长时自动展开，但用户手动收起后不强制打断
      if (widget.steps.length <= 8) _expanded = true;
    }
    // 全部收尾后计划只是存档：自动收起，把屏幕还给结论
    final allDone = widget.steps.isNotEmpty &&
        widget.steps.every((s) => s.status == PlanStepStatus.completed);
    final wasAllDone = oldWidget.steps.isNotEmpty &&
        oldWidget.steps.every((s) => s.status == PlanStepStatus.completed);
    if (allDone && !wasAllDone) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final steps = widget.steps;
    if (steps.isEmpty) return const SizedBox.shrink();
    final tc = widget.tc;
    final ui = AgentUiText.of(context);
    final currentIndex =
        steps.indexWhere((s) => s.status == PlanStepStatus.inProgress);
    final doneCount =
        steps.where((s) => s.status == PlanStepStatus.completed).length;
    // 收起时把"当前在做哪一步"带到标题行：只留进度数字等于把计划藏没了
    final headerLabel = !_expanded && currentIndex >= 0
        ? '${ui.step(currentIndex + 1)} · ${steps[currentIndex].title}'
        : '';

    return Container(
      margin: widget.margin,
      decoration: BoxDecoration(
        color: tc.agentCardFill,
        borderRadius: BorderRadius.circular(rCard),
        border: Border.all(color: tc.agentCardBorder, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  Icon(Icons.checklist_rounded, size: 15, color: tc.textSub),
                  const SizedBox(width: 6),
                  Text(
                    ui.planTitle,
                    style: TextStyle(
                      color: tc.textMain,
                      fontSize: fSmall,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    ui.planByAi,
                    style: TextStyle(
                      color: tc.textSub,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 设计稿 count-chip：完成/总数以胶囊徽标呈现，其余统计留给收起行
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
                    decoration: BoxDecoration(
                      // v4 方角徽标：rFull 胶囊改为 rXSmall。
                      borderRadius: BorderRadius.circular(rXSmall),
                      border: Border.all(color: tc.border, width: 1),
                    ),
                    child: Text(
                      '$doneCount/${steps.length}',
                      style: TextStyle(
                        color: tc.textSub,
                        fontSize: fMicro,
                        fontFamily: kMonoFontFamily,
                        fontFamilyFallback: kMonoFontFallback,
                        fontFeatures: kTabularFigures,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (headerLabel.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        headerLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          color: tc.textSub,
                          fontSize: fMicro,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ] else
                    const Spacer(),
                  const SizedBox(width: 4),
                  Icon(
                    _expanded ? Icons.expand_more : Icons.chevron_right,
                    size: 16,
                    color: tc.textSub,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            Divider(height: 1, color: tc.hairline),
            _buildExpandedList(ui, currentIndex),
          ],
        ],
      ),
    );
  }

  Widget _buildExpandedList(AgentUiText ui, int currentIndex) {
    final list = Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ..._visibleSteps().asMap().entries.map((entry) => _buildStepRow(
                entry.value,
                isCurrentStep: entry.key == currentIndex,
              )),
          if (widget.steps.length > _collapsedLimit && !_showAll)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: InkWell(
                onTap: () => setState(() => _showAll = true),
                child: Text(
                  ui.expandAll(widget.steps.length),
                  style: TextStyle(
                    color: widget.tc.run,
                    fontSize: fMicro,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    if (widget.maxHeight == null) return list;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight!),
      child: SingleChildScrollView(child: list),
    );
  }

  List<PlanStep> _visibleSteps() {
    if (_showAll) return widget.steps;
    return widget.steps.take(_collapsedLimit).toList(growable: false);
  }

  Widget _buildStepRow(PlanStep step, {required bool isCurrentStep}) {
    final tc = widget.tc;
    final (icon, color) = _statusVisual(step.status);
    final isCurrent = step.status == PlanStepStatus.inProgress;
    final titleColor = switch (step.status) {
      PlanStepStatus.completed => tc.textSub,
      PlanStepStatus.skipped => tc.textMuted,
      PlanStepStatus.failed => tc.error,
      PlanStepStatus.inProgress => tc.textMain,
      PlanStepStatus.pending => tc.textBody,
    };

    return Container(
      margin: const EdgeInsets.only(bottom: 2),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        // v4：当前步用 run 语义色 wash 标出，非当前步与面板同底。
        color: isCurrent ? tc.runBg : tc.agentCardFill,
        borderRadius: BorderRadius.circular(rSmall),
        border: isCurrent ? Border.all(color: tc.runLine) : null,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            // 设计稿 .pulse：只有进行中的步骤图标做呼吸闪烁。
            // 闪烁由外层 pulseInProgress 门控：任务不在跑时必须停表，
            // 否则一个 13px 图标会把整窗重绘钉在刷新率上。
            child: isCurrent
                ? _PulsingIcon(
                    icon: icon,
                    size: 13,
                    color: color,
                    animate: widget.pulseInProgress,
                  )
                : Icon(icon, size: 13, color: color),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  step.title,
                  style: TextStyle(
                    color: titleColor,
                    fontSize: fSmall,
                    height: 1.35,
                    fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                    decoration: step.status == PlanStepStatus.skipped
                        ? TextDecoration.lineThrough
                        : null,
                    decorationColor: tc.textMuted,
                  ),
                ),
                if (isCurrentStep &&
                    widget.currentCommand != null &&
                    widget.currentCommand!.trim().isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Icon(Icons.terminal, size: 10, color: tc.textSub),
                      const SizedBox(width: 3),
                      Expanded(
                        child: Text(
                          widget.currentCommand!.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tc.textSub,
                            fontSize: fMicro,
                            fontFamily: kMonoFontFamily,
                            fontFamilyFallback: kMonoFontFallback,
                            fontFeatures: kTabularFigures,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          if (step.hostIds.isNotEmpty) ...[
            const SizedBox(width: 4),
            Text(
              step.hostIds.join(', '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tc.textSub,
                fontSize: fMicro,
                fontFamily: kMonoFontFamily,
                fontFamilyFallback: kMonoFontFallback,
                fontFeatures: kTabularFigures,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ],
      ),
    );
  }

  (IconData, Color) _statusVisual(PlanStepStatus status) {
    final tc = widget.tc;
    switch (status) {
      case PlanStepStatus.completed:
        return (Icons.check_circle, tc.ok);
      case PlanStepStatus.inProgress:
        return (Icons.radio_button_checked, tc.run);
      case PlanStepStatus.failed:
        return (Icons.error, tc.error);
      case PlanStepStatus.skipped:
        return (Icons.remove_circle_outline, tc.textMuted);
      case PlanStepStatus.pending:
        return (Icons.radio_button_unchecked, tc.textSub);
    }
  }
}

/// 进行中步骤图标的呼吸闪烁（对应设计稿 .pulse：600ms 单程 + reverse，
/// 一个完整呼吸周期 1.2s）。
///
/// [animate] 为 false 时控制器停表并定格在 1.0（opacity 1.0 / scale 1.0），
/// 视觉上就是一个正常图标，且不再调度任何帧。
class _PulsingIcon extends StatefulWidget {
  final IconData icon;
  final double size;
  final Color color;
  final bool animate;

  const _PulsingIcon({
    required this.icon,
    required this.size,
    required this.color,
    required this.animate,
  });

  @override
  State<_PulsingIcon> createState() => _PulsingIconState();
}

class _PulsingIconState extends State<_PulsingIcon>
    with SingleTickerProviderStateMixin {
  /// 单程时长。设计稿 .pulse 是 1.2s 一个来回，reverse 模式下单程取一半。
  static const Duration _pulseHalfCycle = Duration(milliseconds: 600);

  /// 呼吸两端点。下限 0.45 是设计稿给出的最小不透明度（再低会读成"禁用"），
  /// 尺寸缩到 0.85 保证 13px 图标在小尺寸下仍能看出缩放而不糊。
  static const double _opacityMin = 0.45;
  static const double _opacityMax = 1.0;
  static const double _scaleMin = 0.85;
  static const double _scaleMax = 1.0;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _pulseHalfCycle,
  );
  late final Animation<double> _opacity = Tween<double>(
    begin: _opacityMin,
    end: _opacityMax,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
  late final Animation<double> _scale = Tween<double>(
    begin: _scaleMin,
    end: _scaleMax,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));

  @override
  void initState() {
    super.initState();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _PulsingIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate != oldWidget.animate) _syncAnimation();
  }

  /// 按 [widget.animate] 起停循环。
  ///
  /// 停表时把 value 定到 1.0 而不是 0：否则画面会停在半透明/半缩放上，
  /// 看起来像"闪到一半卡住"。这里只在 initState / didUpdateWidget 调用，
  /// 不在 build 里写值 —— build 期间改 AnimationController 会与
  /// 正在进行的构建帧冲突。
  void _syncAnimation() {
    if (widget.animate) {
      if (!_controller.isAnimating) _controller.repeat(reverse: true);
    } else {
      _controller.stop();
      _controller.value = 1.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 始终维持 FadeTransition + ScaleTransition 的结构（只是控制器是否在跑）：
    // 换成条件分支会在状态切换的同一帧替换子树，InkWell 的悬停/按压态
    // 和最近滚动位置都会被重建掉。
    return FadeTransition(
      opacity: _opacity,
      child: ScaleTransition(
        scale: _scale,
        child: Icon(widget.icon, size: widget.size, color: widget.color),
      ),
    );
  }
}
