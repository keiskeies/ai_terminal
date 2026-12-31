import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:go_router/go_router.dart';
import 'package:xterm/xterm.dart';
import '../core/builtin_runbook_i18n.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/settings_catalog.dart';
import '../core/terminal_keybindings.dart';
import '../core/terminal_themes.dart';
import '../core/ui_text.dart';
import '../widgets/runbook_icon.dart';
import '../widgets/smart_table.dart';
import '../core/l10n_holder.dart';
import '../core/route_observer.dart';
import '../l10n/app_localizations.dart';
import '../widgets/sftp_panel.dart';
import '../widgets/command_palette.dart';
import '../widgets/nav_drawer.dart';
import '../widgets/ai_bottom_stack.dart';
import '../widgets/ai_empty_state.dart';
import '../widgets/ai_prompt_input.dart';
import '../widgets/model_picker_panel.dart';
import '../widgets/agent_goal_banner.dart';
import '../models/agent_goal.dart';
import '../models/agent_permission_mode.dart';
import '../widgets/session_history_dialog.dart';
import '../widgets/command_history_panel.dart';
import '../widgets/agent_log_dialog.dart';
import '../widgets/agent_command_block.dart';
import '../widgets/agent_event_cards.dart';
import '../widgets/collapsible_message_text.dart';
import '../widgets/operation_sheet.dart';
import '../widgets/plan_panel.dart';
import '../widgets/interrupted_turn_banner.dart';
import '../widgets/reconnecting_banner.dart';
import '../widgets/memory_candidate_card.dart';
import '../models/host_memory_candidate.dart';
import '../widgets/local_dir_auth_dialog.dart';
import '../widgets/instrument.dart';
import '../widgets/tab_item_widget.dart';
import '../utils/interrupted_turn_detector.dart';
import '../utils/command_tracker.dart';
import '../utils/terminal_blocks.dart';
import '../utils/terminal_input_line.dart';
import '../utils/streaming_markdown.dart';
import '../utils/slash_command.dart';
import '../utils/agent_ui_text.dart';
import '../utils/conversation_export.dart';
import '../utils/goal_continuation.dart';
import '../services/agent_tracer.dart';
import '../services/agent_logger.dart';
import '../services/local_terminal_service.dart';
import 'package:flutter/services.dart';
import '../services/daos.dart';
import '../models/runbook.dart';
import '../providers/app_providers.dart';
import '../providers/runbook_provider.dart';
import '../providers/terminal_provider.dart' as tp;
import '../providers/chat_provider.dart';
import '../providers/agent_provider.dart';
import '../models/ai_model_config.dart';
import '../models/ai_endpoint.dart';
import '../services/ai_model_selection_service.dart';
import '../models/host_config.dart';
import '../models/agent_event.dart';
import '../models/agent_model.dart';
import '../models/operation_report.dart';
import '../models/plan_step.dart';
import '../models/command_snippet.dart';
import '../services/ai_service.dart';
import '../services/command_executor.dart';
import '../services/server_monitor_service.dart';
import '../services/change_record_service.dart';
import '../services/checkpoint_service.dart';
import '../models/task_checkpoint.dart';
import '../models/change_plan.dart';
import '../models/task_rollback_report.dart';
import '../services/change_window_service.dart';
import '../services/local_access.dart';
import '../services/session_log_service.dart';
import '../services/port_forward_service.dart';
import '../widgets/port_forward_dialog.dart';
import '../models/change_record.dart';
import '../widgets/server_monitor_panel.dart';
import '../widgets/terminal_view.dart' as term_widget;
import '../widgets/terminal_context_menu.dart';
import '../widgets/terminal_appearance_panel.dart';
import '../utils/terminal_text_actions.dart';
import '../utils/banner_rebuild.dart';
import '../utils/terminal_panes.dart';
import '../utils/quick_keys.dart';
import '../services/pane_session_service.dart';
import '../core/app_toast.dart';
// AI 面板头左侧的 SparkGlyph（brand_mark.dart 里的星标符号）。
import '../widgets/brand_mark.dart' show SparkGlyph;

enum _AiPanelPosition { bottom, right }

/// 面板方向与比例的存盘约定。此前两者都不落盘（每次启动都回到默认值），这里补齐。
///
/// 方向只在桌面显式切换时写：移动端每帧按屏幕方向覆盖，存了也会在竖屏被改回
/// bottom，写它只会让存盘值和实际显示不一致。
void saveAiPanelLayout({
  required bool isMobile,
  required bool savePosition,
  required String position,
  required double ratio,
}) {
  if (savePosition && !isMobile) {
    SettingsDao.set('aiPanelPosition', position);
  }
  SettingsDao.set('aiPanelRatio', ratio);
}

/// 面板方向与比例的读盘解析，与 [saveAiPanelLayout] 成对。
///
/// 规则：只有显式存过且合法的才覆盖默认值；比例一律夹回合法区间。
/// 抽成纯函数是因为"存进去"和"读出来"是两条独立的路径，只测前者会漏掉
/// 老用户被新默认值翻转、以及脏数据把面板拉成 0 宽这两种失效。
({String position, double ratio}) resolveAiPanelLayout({
  required Object? storedPosition,
  required Object? storedRatio,
  required String defaultPosition,
  required double defaultRatio,
  required double minRatio,
  required double maxRatio,
}) {
  // 悬浮模式已移除。老用户存的 'overlay' 会落到这里被判为非法值，
  // 回落到默认 right —— 正是想要的迁移结果（悬浮卡片不再存在）。
  final position = (storedPosition == 'bottom' || storedPosition == 'right')
      ? storedPosition as String
      : defaultPosition;
  var ratio = defaultRatio;
  if (storedRatio is num) {
    ratio = storedRatio.toDouble();
    if (ratio < minRatio) ratio = minRatio;
    if (ratio > maxRatio) ratio = maxRatio;
  }
  return (position: position, ratio: ratio);
}

/// 80 列最小终端宽度估算：字号 × 经验字宽比 × 80，再加终端内边距与滚动条。
///
/// 拿不到运行时字号度量，用保守上界的字宽比 —— 宁可让面板宽一点，
/// 也不能让 vim/htop 之类的满屏程序被挤到 80 列以下。
double minTerminalWidthForFontSize(double fontSize) =>
    (fontSize * 0.62 * 80 + 24).toDouble();

/// 计算 AI 面板尺寸：先按 [ratio] 取值，再执行 80 列保护 ——
/// 终端一侧剩余宽度不足 80 列时，面板必须缩到 `totalW - 80列宽`。
/// 纯函数，便于单测覆盖「窗口太窄时面板封顶」这条不变量。
double aiPanelSizeFor({
  required double totalExtent,
  required double ratio,
  required bool enforce80Cols,
  required double fontSize,
  required double minRatio,
  required double maxRatio,
}) {
  var size =
      (totalExtent * ratio).clamp(0.0, totalExtent * maxRatio).toDouble();
  if (enforce80Cols && totalExtent > 0) {
    final maxPanel = totalExtent - minTerminalWidthForFontSize(fontSize);
    if (maxPanel <= 0) {
      // 窗口本身放不下「80 列 + 最小面板」：宽度优先给终端，面板留最小可用值。
      size = (totalExtent * minRatio).toDouble();
    } else {
      final minPanel = totalExtent * minRatio;
      size = size
          .clamp(minPanel < maxPanel ? minPanel : maxPanel, maxPanel)
          .toDouble();
    }
  }
  return size;
}

/// AI 回答正文（Markdown）的样式表。
///
/// 回答正文在历史消息与流式增量两条路径上都经
/// [_TerminalPageState._buildMarkdownText] 渲染，样式统一从这里取；抽成顶层
/// 纯函数便于测试直接断言字号 / 字重，不移动任何状态。
///
/// 正文用 fAgentBody（与 fBody 同档 13px）+ w400：13px 中文在 w500 下发糊，
/// 而且和 h3/加粗的 w600/w700 拉不开字重差。`strong`/`em` 不在这里覆盖——
/// flutter_markdown 的基样式会给 strong 合并上 w700、em 合并上斜体，叠在 w400
/// 正文上仍然清晰可见（见 `agent_answer_typography_test.dart`）。
MarkdownStyleSheet buildAgentMarkdownStyle(ThemeColors theme) {
  return MarkdownStyleSheet(
    p: TextStyle(
      color: theme.textMain,
      height: 1.5,
      // Agent 正文与 fBody 同档，压得住同一条回答里的 h2(14) 与代码(13)
      fontSize: fAgentBody,
      fontWeight: FontWeight.w400,
    ),
    h1: TextStyle(
        color: theme.textMain, fontSize: fTitle, fontWeight: FontWeight.bold),
    h2: TextStyle(
        color: theme.textMain,
        fontSize: fSubtitle,
        fontWeight: FontWeight.bold),
    h3: TextStyle(
        color: theme.textMain, fontSize: fBody, fontWeight: FontWeight.w600),
    code: TextStyle(
      fontFamily: kMonoFontFamily,
      fontFamilyFallback: kMonoFontFallback,
      fontSize: fMono,
      fontWeight: FontWeight.w500,
      color: theme.brand,
    ),
    listBullet: TextStyle(color: theme.brand, fontSize: fAgentBody),
    blockquote: TextStyle(
      color: theme.textSub,
      fontStyle: FontStyle.italic,
      fontWeight: FontWeight.w500,
    ),
    blockquoteDecoration: BoxDecoration(
      border: Border(left: BorderSide(color: theme.brand, width: 2)),
    ),
    blockquotePadding: const EdgeInsets.only(left: 8),
    // AI 常用 `---` 分隔章节，默认是 5px 粗灰线，过于抢眼；改成细线
    horizontalRuleDecoration: BoxDecoration(
      border: Border(
        top: BorderSide(color: theme.border, width: 1),
      ),
    ),
  );
}

class TerminalPage extends ConsumerStatefulWidget {
  final String? hostId; // null = 本地终端

  /// 测试注入用：强制「手机布局」分支。null = 按平台判断（生产默认）。
  ///
  /// 手机布局（底部栈压缩、触控尺寸、顶栏 40px 命中区）只认平台布尔值，
  /// widget test 在 macOS/Linux 上跑不出这些分支；注入后测试可覆盖两端。
  final bool? isMobileOverride;

  const TerminalPage({super.key, this.hostId, this.isMobileOverride});

  @override
  ConsumerState<TerminalPage> createState() => _TerminalPageState();
}

/// 顶栏动作按钮（设计稿 `.top-act`）的桌面边长：32px 见方。
const double kTopActDesktopExtent = 32;

/// 顶栏动作按钮在手机上的命中区边长（WP5b）。
///
/// 设计稿的 32px 在手机上低于最小触控目标：WP5b 要求手机高频可点目标
/// ≥ 40dp。Material 指引给的是 48dp，但顶栏高度固定为
/// `_TerminalPageState._kTopBarHeight` = 42（多处测试/布局按 42dp 视口写死，
/// 不能抬高），48 放不下，因此取 40（栏内上下各余 1px）。手机紧凑顶栏只保留
/// AI + ⋯ 两个动作：40×2 + 间距 4 = 84px，横向空间足够；桌面分支仍为 32，
/// 不改密度。
const double kTopActMobileExtent = 40;

/// "+" 新标签按钮宽度（桌面）：v4 `.tab.add{width:34px;padding:0;justify-content:center}`。
/// 手机端沿用 [kTopActMobileExtent]（≥40dp 触控目标，R6）。
const double kAddTabWidth = 34;

/// 面板 / 坞 / 消息区 / 终端文字共用的水平内边距（v4 内容列 14dp）。
///
/// 顶栏右侧动作组也用它收边：最后一个图标的可见右缘 = 内容列，与左侧首个
/// 标签的文字起点对齐；顶栏内标签区靠左、动作组靠右，两边都不再有独立口径。
const double _kAiPanelHPad = 14;

/// 底坞四边留白与坞内行间距：统一 14（与 [_kAiPanelHPad] 同档）。
/// 之前按方案页 `.dock{padding:10px 14px 10px}` 做成「上下 10 / 左右 14」，
/// 加上分隔线居中在 5px 热区里留下的 2dp 死边，肉眼看到的是上 10 / 下 10 /
/// 右 14 / 左 16 四个不同的数。现在四边同为 14：分隔线贴面板侧、坞顶到工具
/// 栏 14、工具栏到输入框 14、输入框到窗口底 14。
const double _kDockVPad = 14;

/// 顶栏动作按钮（WP5b/WP5c）：纯图标、圆角方块，键盘可聚焦、读屏可识别。
///
/// - 尺寸：桌面 [kTopActDesktopExtent]（32×32），手机 [kTopActMobileExtent]
///   （40×40）—— 既是视觉尺寸也是命中区（[GestureDetector] 用 opaque）。
/// - 焦点：桌面键盘 Tab 可走到，焦点态在控件前景画 [kFocusRingWidth] 宽、
///   [rSmall] 圆角的品牌青环（与抽屉 `_Tap` 同一套模式）。
/// - 激活：指针点击走 [GestureDetector.onTap]；键盘 Enter/Space 走
///   [FocusableActionDetector] 的 [ActivateIntent]。两条路径互不嵌套，
///   一次激活只调用 onTap 一次。`onTap == null` 时不可聚焦、不可激活。
/// - 语义：`Semantics(button: true, selected: active)`，读屏能区分开关态；
///   悬浮提示仍由外层 [Tooltip] 提供。
class _TopActButton extends StatefulWidget {
  const _TopActButton({
    required this.icon,
    required this.tooltip,
    required this.extent,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final double extent;
  final bool active;
  final VoidCallback? onTap;

  @override
  State<_TopActButton> createState() => _TopActButtonState();
}

class _TopActButtonState extends State<_TopActButton> {
  bool _showFocusRing = false;

  void _onShowFocusHighlight(bool show) {
    // FAD 文档说明 unmount 时不会回调；这里仍做 mounted 防护，避免销毁态 setState。
    if (!mounted || _showFocusRing == show) return;
    setState(() => _showFocusRing = show);
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final enabled = widget.onTap != null;
    // v4 `.tbtn`：默认透明底 + t3 图标；开启态 s2 底（dataCard）+ line 边 +
    // t1 图标 —— 中性色表达「已开」，不再用亮蓝底 + 亮蓝边抢标签区。
    // 图标压到 14，26×26 的可见块居中放在 32/40 命中区里（命中区尺寸由测试钉死）。
    final color =
        widget.active ? tc.textMain : (enabled ? tc.textSub : tc.textMuted);
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor:
            enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onShowFocusHighlight: _onShowFocusHighlight,
        actions: enabled
            ? <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
                  widget.onTap!();
                  return null;
                }),
              }
            : null,
        child: Semantics(
          button: true,
          selected: widget.active,
          enabled: enabled,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: SizedBox(
              width: widget.extent,
              height: widget.extent,
              child: Center(
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: _showFocusRing
                      ? BoxDecoration(
                          borderRadius: BorderRadius.circular(rXSmall),
                          border: Border.all(
                            color: tc.brand,
                            width: kFocusRingWidth,
                          ),
                        )
                      : const BoxDecoration(),
                  child: AnimatedContainer(
                    duration: animFast,
                    width: widget.extent > 36 ? 34 : 26,
                    height: widget.extent > 36 ? 34 : 26,
                    decoration: BoxDecoration(
                      color: widget.active ? tc.dataCard : Colors.transparent,
                      borderRadius: BorderRadius.circular(rXSmall),
                      border: Border.all(
                        color: widget.active ? tc.border : Colors.transparent,
                        width: 1,
                      ),
                    ),
                    child: Icon(widget.icon, size: 15, color: color),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 可点击区域的统一包装：手型光标 + 整块可命中 + 键盘可聚焦（WP5a/WP5c）。
///
/// 裸 GestureDetector 不改光标，控件在桌面上会看着像静态装饰；也不参与焦点树，
/// 键盘 Tab 走不到、焦点不可见。交互态的实现是 [_Clickable]（镜像抽屉 `_Tap`：
/// FocusableActionDetector + 2px 品牌青前景焦点环 + Semantics(button)）。
///
/// `onTap == null` 时保留改前的非交互行为（无焦点、无按钮语义），调用点
/// （如重连中的断开角标）不用分叉。
Widget _clickable({
  VoidCallback? onTap,
  required Widget child,
  BorderRadiusGeometry borderRadius =
      const BorderRadius.all(Radius.circular(rSmall)),
}) {
  if (onTap == null) {
    return MouseRegion(
      cursor: MouseCursor.defer,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: null,
        child: child,
      ),
    );
  }
  return _Clickable(onTap: onTap, borderRadius: borderRadius, child: child);
}

/// [_clickable] 的交互实现：焦点可见 + 键盘激活 + 按钮语义。
///
/// 指针点击仍走 [GestureDetector.onTap]，键盘 Enter/Space 走 FAD 的
/// [ActivateIntent]，两条路径互不嵌套（一次激活只回调一次 onTap）。
class _Clickable extends StatefulWidget {
  const _Clickable({
    required this.onTap,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(rSmall)),
  });

  final VoidCallback onTap;
  final Widget child;

  /// 焦点环的圆角形状，应与控件自身底色/描边的圆角一致（胶囊用 rFull、
  /// 方向键用小圆角），否则环会浮在形体外。默认 rSmall。
  final BorderRadiusGeometry borderRadius;

  @override
  State<_Clickable> createState() => _ClickableState();
}

class _ClickableState extends State<_Clickable> {
  bool _showFocusRing = false;

  void _onShowFocusHighlight(bool show) {
    // FAD 文档说明 unmount 时不会回调；这里仍做 mounted 防护，避免销毁态 setState。
    if (!mounted || _showFocusRing == show) return;
    setState(() => _showFocusRing = show);
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return FocusableActionDetector(
      mouseCursor: SystemMouseCursors.click,
      onShowFocusHighlight: _onShowFocusHighlight,
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
          widget.onTap();
          return null;
        }),
      },
      child: Semantics(
        button: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: _showFocusRing
                ? BoxDecoration(
                    borderRadius: widget.borderRadius,
                    border: Border.all(
                      color: tc.brand,
                      width: kFocusRingWidth,
                    ),
                  )
                : const BoxDecoration(),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

class _TerminalPageState extends ConsumerState<TerminalPage>
    with RouteAware, WidgetsBindingObserver {
  Terminal? _terminal;

  /// 顶栏「外观」浮层：主题模式 + 配色 + 字号。都要边切边看，所以是浮层不是页面。
  final _appearanceMenu = MenuController();

  /// initState 时捕获的 Agent notifier。dispose 里不能再读 ref：
  /// 那时 element 已 disposed，ref.read 会抛 StateError 并中断后续资源回收。
  AgentNotifier? _agentNotifier;

  /// 尚无任何标签可承载时的提示（例如路由里的 hostId 已不存在）。
  /// 连接阶段本身记在 TerminalTab.status 上，页面不再持有副本。
  String? _placeholderError;
  // ====== Per-tab 本地状态 ======
  String? _currentTabId;
  final Map<String, String?> _tabExecutingCommand = {};
  final Map<String, Set<String>> _tabExecutedCommands = {};
  final Map<String, String?> _tabPendingConfirm = {}; // 等待内联确认的危险命令
  final Map<String, Terminal> _tabTerminals = {}; // 每个 tab 独立的 Terminal 实例
  final Map<String, String> _tabAiInputText = {}; // 每个 tab 独立的 AI 输入框文字

  /// 已成功回滚的变更 id（用于操作单即时反馈）
  final Set<String> _rolledBackChangeIds = {};

  /// 已整体回滚的任务 checkpoint id（WP2）
  final Set<String> _rolledBackTaskIds = {};
  bool _rollbackBusy = false;

  /// 正在重连的主机名称（非 null 时显示"连接恢复中"横幅）
  String? _reconnectingHostLabel;

  /// 自动重连的定时器与退避计数已下沉到 TerminalNotifier（A2）；
  /// 页面只订阅"重连完成"事件来做 UI 副作用。
  StreamSubscription<String>? _reconnectSub;
  // tab 对象在 provider 里原地复用，prev/next state 拿到的是同一实例，
  // 状态迁移必须自己记上一帧的值
  final Map<String, tp.TabStatus> _lastTabStatus = {};

  /// 会话日志（设置开启时对新开标签生效）：每 tab 一个录制器
  bool _sessionLogEnabled = false;
  final Map<String, SessionRecorder> _sessionRecorders = {};

  /// 端口转发：每 tab 一个管理器，关标签时 dispose
  final Map<String, PortForwardService> _portForwardServices = {};

  // AI 面板默认布局（从设置加载，新 tab 继承；每个 tab 可在会话内独立覆盖）
  _AiPanelPosition _defaultAiPanelPosition = _AiPanelPosition.right;
  // 设计稿 v4 `.ai{width:436px}`：AI 列是 **固定 436 逻辑 px**，不随窗口缩放。
  // 之前存的是比例（1280 窗口下 0.25 正好 320），窗口一放大面板就跟着涨到
  // 500 多，终端被挤成一条；后来改成固定像素但沿用旧稿的 320 —— 比 v4 方案页
  // 窄了 116px，头部/底坞里的 chip 一行排不开、空态示例被迫折三行，实机看着
  // 逼仄。现在默认就是 436px（1280 窗口下终端仍剩 844px ≥ 80 列 713.6px）；
  // 只有用户真的拖过分隔条才写入像素键 aiPanelWidthV3。
  //
  // 为什么升到 V3：V2 是在 v4 之前存的（旧默认 320 / 旧比例口径），老用户一拖
  // 过的宽度（实测 748px，占满 1269 窗口的 59%）会一直盖住 v4 的 436 默认 ——
  // 面板被撑成一大片，工具栏右侧空出近 900px、空态示例孤零零浮在中间，看着
  // 就不是方案页那滋味。旧键 V2 彻底忽略，下次重启回到 436；在 v4 下重新拖动
  // 才写 V3。
  static const double _kAiPanelDefaultWidth = 436;
  // 底部堆叠（窄窗口 / 手机竖屏）的默认高度：旧稿 320px，底坞四边内边距统一
  // 14 后最坏态底栏 326px（10 垂直边距时是 318），320 会让面板列溢出 6px，
  // 所以升到 336。横向 436px 是列宽，不能直接拿来当行高——360×640 竖屏下
  // 436 → clamp 到 448 会 overflow；336 仍 ≤ 0.7×640。
  static const double _kAiPanelBottomDefaultHeight = 336;
  // 真正参与布局的是像素宽度（null = 用 436）。比例只在渲染时按容器换算，
  // 不再持久化 —— 旧键 aiPanelRatioV2 里 0.4 这类历史值正是把面板撑大的原因。
  double? _defaultAiPanelWidth;
  bool _defaultAiPanelVisible = false;
  // 设计稿「宽度与下限」：辅助面板不低于 240px。1280px 窗口下 0.19 ≈ 243px，
  // 比原来的 0.15（≈192px，胶囊和命令行都会换行）更贴近设计下限。
  static const double _minPanelRatio = 0.19;
  static const double _maxPanelRatio = 0.7;

  // 每个 tab 独立的 AI 面板可见性 / 方位 / 宽度比例
  final Map<String, bool> _tabAiPanelVisible = {};
  final Map<String, _AiPanelPosition> _tabAiPanelPosition = {};
  final Map<String, double?> _tabAiPanelWidth = {};

  bool _aiPanelVisibleFor(String? tabId) => tabId == null
      ? _defaultAiPanelVisible
      : (_tabAiPanelVisible[tabId] ?? _defaultAiPanelVisible);
  _AiPanelPosition _aiPanelPositionFor(String? tabId) => tabId == null
      ? _defaultAiPanelPosition
      : (_tabAiPanelPosition[tabId] ?? _defaultAiPanelPosition);
  double? _aiPanelWidthFor(String? tabId) => tabId == null
      ? _defaultAiPanelWidth
      : (_tabAiPanelWidth[tabId] ?? _defaultAiPanelWidth);

  // 拖分隔条时的高频尺寸只走这条 notifier，不进 setState。
  //
  // 整页 setState 会连带重建顶栏、所有 Offstage tab 工作区、Agent 消息列表
  // 和终端 widget 树 —— 手机上一帧的构建量就超过 16ms，拖动直接掉帧。
  // 现在只有"分栏 + 手柄"这棵子树跟着重建，终端与 Agent 面板传的是同一个
  // widget 实例，Flutter 在 updateChild 里短路，不再重建它们的子树。
  final Map<String, ValueNotifier<double?>> _tabPanelDragWidth = {};

  ValueNotifier<double?> _panelDragNotifierFor(String? tabId) =>
      _tabPanelDragWidth.putIfAbsent(
          tabId ?? '', () => ValueNotifier<double?>(null));

  /// [updateDefault] 表示是否同步写全局默认并落盘。用户显式切开关时为 true；
  /// 仅对某个（可能是后台）tab 调整自身面板态时为 false，避免后台 tab 渗透全局。
  void _setAiPanelVisible(String? tabId, bool visible,
      {bool updateDefault = true}) {
    if (tabId != null) _tabAiPanelVisible[tabId] = visible;
    if (!updateDefault) return;
    _defaultAiPanelVisible = visible;
    SettingsDao.set('aiPanelVisible', visible);
  }

  void _setAiPanelPosition(String? tabId, _AiPanelPosition position,
      {bool updateDefault = true}) {
    if (tabId != null) _tabAiPanelPosition[tabId] = position;
    if (!updateDefault) return;
    _defaultAiPanelPosition = position;
    SettingsDao.set('aiPanelPosition', position.name);
  }

  // 专注模式（per-tab）：终端独占。只压制可见性，不销毁 AI/SFTP/监控的
  // 各自状态 —— 退出专注模式后一切按原样回来。
  final Map<String, bool> _tabFocusMode = {};
  // 每个 tab 的粘滞修饰键状态（底部快捷栏 Ctrl/Shift/Alt）。下一个输入字符
  // 消费一次后复位；见 utils/quick_keys.dart 的 encodeWithModifiers。
  final Map<String, StickyModifiers> _tabStickyMods = {};
  bool _isFocusModeFor(String? tabId) =>
      tabId != null && (_tabFocusMode[tabId] ?? false);

  void _toggleFocusMode() {
    final tabId = _currentTabId;
    if (tabId == null) return;
    setState(() => _tabFocusMode[tabId] = !_isFocusModeFor(tabId));
  }

  /// AI 面板的实际可见性：专注模式压制一切浮层。
  bool _effectiveAiVisible(String? tabId) =>
      !_isFocusModeFor(tabId) && _aiPanelVisibleFor(tabId);

  /// 新 tab 创建时把当前默认布局快照到自己的 map。
  /// 必须快照而不是一直读默认值：否则另一个 tab 改布局时，已有的 tab 会跟着变。
  void _initTabPanelState(tp.TerminalTab tab) {
    _tabAiPanelVisible.putIfAbsent(tab.id, () => _defaultAiPanelVisible);
    _tabAiPanelPosition.putIfAbsent(tab.id, () => _defaultAiPanelPosition);
    _tabAiPanelWidth.putIfAbsent(tab.id, () => _defaultAiPanelWidth);
    final hostKey = tab.isLocal ? 'local' : tab.hostId;
    _tabMonitorVisible.putIfAbsent(
        tab.id, () => _monitorDefaultVisibleHosts.contains(hostKey));
  }

  // 监控可见性的默认值仍按 host 持久化；每个 tab 在会话内有独立覆盖
  final Set<String> _monitorDefaultVisibleHosts = {};
  final Map<String, bool> _tabMonitorVisible = {};

  bool _monitorVisibleFor(tp.TerminalTab? tab) {
    if (tab == null) return false;
    final hostKey = tab.isLocal ? 'local' : tab.hostId;
    return _tabMonitorVisible[tab.id] ??
        _monitorDefaultVisibleHosts.contains(hostKey);
  }

  /// 移动端方向变化只调整当前 tab 的方位，不覆盖其它 tab
  ///
  /// 手机已在系统层锁竖屏（MainActivity / Info.plist），这里只对平板生效。
  void _updateMobilePositionForActive() {
    if (!_isMobile) return;
    final tabId = _currentTabId;
    if (tabId == null) return;
    final orientation = MediaQuery.orientationOf(context);
    final target = orientation == Orientation.landscape
        ? _AiPanelPosition.right
        : _AiPanelPosition.bottom;
    if (_aiPanelPositionFor(tabId) != target) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _tabAiPanelPosition[tabId] = target;
        });
      });
    }
  }

  // Per-tab 监控服务缓存（key = tab.id；同服务器多 tab 各自独立历史）
  final Map<String, ServerMonitorService> _monitorServices = {};

  // AI 输入框焦点状态（移动端键盘避让）
  bool _aiInputFocused = false;

  /// 键盘（IME）是否顶起 —— 只用来决定底部快捷按键行是否让位。
  ///
  /// 为什么不用 `MediaQuery.viewInsetsOf`：这个页面开了
  /// `resizeToAvoidBottomInset: true`，Scaffold 会把交给 body 的 MediaQuery 中
  /// 的 bottom inset 直接摘掉（scaffold.dart 的
  /// `removeBottomInset: _resizeToAvoidBottomInset`），body 里读到的
  /// viewInsets.bottom 恒为 0，判定永远不成立（此前那行快捷栏因此从未隐藏过）；
  /// 而在页面层订阅 MediaQuery 又会让整页跟着 IME 动画每帧重建。
  ///
  /// 这里改为自己听 `didChangeMetrics`，用一条 notifier 只驱动那一行子树。
  /// 读的是 `View.of(context).viewInsets`（未经 Scaffold 处理的平台值，物理像素，
  /// 只判 > 0）。
  final ValueNotifier<bool> _keyboardUp = ValueNotifier<bool>(false);

  // SFTP 侧面板（桌面端）- Per-tab 独立状态
  final Map<String, bool> _tabSftpVisible = {}; // 每个 tab 的 SFTP 面板是否可见
  // 终端右键「在 SFTP 中定位」传入的初始目录（进面板后消费一次）
  final Map<String, String> _tabSftpInitialPath = {};
  double _sftpPanelWidth = 320;
  // 设计稿「宽度与下限」：辅助面板不低于 240px，终端不低于 80 列。
  static const double _minSftpWidth = 240;

  /// 顶栏高度：设计稿 .topbar 42px（32px 控件 + 上下各 5px）。
  static const double _kTopBarHeight = 42;

  // SFTP 与 AI 正交摆放：AI 在右 → SFTP 落到底部条；底部条高度独立可调
  double _sftpPanelHeight = 240;
  static const double _minSftpHeight = 150;
  static const double _maxSftpHeight = 420;

  // 延迟 resize：记录最后需要同步尺寸的 tab
  tp.TerminalTab? _lastResizeTab;
  // R2: 保留 _switchToTab 的 150ms resize Timer 引用，便于切换 tab / dispose 时取消
  // 旧实现 inline 创建 Timer 不保留引用，导致 widget_test 中 dispose 后 Timer 仍 pending
  Timer? _resizeTimer;
  // onResize 的合并窗口：每个 key（tab.id / paneId）一个待发的最终尺寸
  final Map<String, Timer> _ptyResizeTimers = {};
  final Map<String, (int, int)> _ptyResizeSent = {};
  Timer? _chatScrollThrottle;
  static const double _maxSftpWidth = 600;

  bool get _isMobile =>
      widget.isMobileOverride ?? (Platform.isAndroid || Platform.isIOS);

  // Per-tab 状态便捷访问器（自动根据 _currentTabId 读写对应 tab 的状态）
  // 注意：命令执行/确认的写入路径已改用 tab.id 显式寻址（见 _executeLineDirectly），
  // 不再经过这些隐式 getter，避免 await 期间切 tab 写错对象。
  String? get _executingCommand =>
      _currentTabId != null ? _tabExecutingCommand[_currentTabId!] : null;
  String? get _pendingConfirmCommand =>
      _currentTabId != null ? _tabPendingConfirm[_currentTabId!] : null;
  set _pendingConfirmCommand(String? v) {
    if (_currentTabId != null) _tabPendingConfirm[_currentTabId!] = v;
  }

  final _scrollController = ScrollController();

  /// 每个 tab 独立的聊天滚动控制器/滚动状态；切 tab 不再共用一个 offset。
  final Map<String, ScrollController> _chatScrollControllers = {};
  final Map<String, bool> _tabShowScrollToBottom = {};
  final Map<String, bool> _tabAutoScroll = {};

  bool get _autoScrollChat => _tabAutoScroll[_currentTabId] ?? true;
  set _autoScrollChat(bool value) {
    if (_currentTabId != null) _tabAutoScroll[_currentTabId!] = value;
  }

  /// 每个 tab 的终端输出订阅：常驻，不随 tab 切换取消。
  /// 这样后台 tab 的 PTY 输出会继续写进它自己的 Terminal 缓冲。
  final Map<String, StreamSubscription<String>> _tabOutputSubscriptions = {};
  final Map<String, StreamSubscription<String>> _tabChatOutputSubscriptions =
      {};

  /// 终端输出到聊天上下文的批量缓冲：
  /// 高频输出（构建日志、tail -f）下不再每个 chunk 做 ANSI 清洗 + provider 通知。
  final Map<String, StringBuffer> _tabChatOutputBuffers = {};
  final Map<String, Timer> _tabChatOutputTimers = {};
  final Map<String, StringBuffer> _tabTermWriteBuffers = {};
  final Map<String, Timer> _tabTermWriteTimers = {};

  /// 每 tab 的命令捕获器：从屏幕输入行抓回车执行的命令（见 utils/command_tracker.dart）
  final Map<String, CommandTracker> _tabCommandTrackers = {};

  /// 每 tab 的 OSC 133 命令块（shell 装了集成才有；没有则恒空，菜单不出该项）
  final Map<String, TerminalBlockTracker> _tabBlockTrackers = {};

  // —— 分屏（文档 §4 方案 B）——
  //
  // 三个表都以 **paneId** 为键，且只装额外 pane：首屏的 id 就是 tabId，
  // 它的 Terminal / 订阅 / 会话早就挂在 tabId 上了（`_tabTerminals` 等），
  // 再登记一份就会有第二份真相。首屏因此天然就是 AI 绑定的那一屏。
  final Map<String, PaneLayout> _tabPaneLayout = {};
  final Map<String, Terminal> _paneTerminals = {};
  final Map<String, StreamSubscription<String>> _paneOutputSubscriptions = {};
  final Map<String, StringBuffer> _paneTermWriteBuffers = {};
  final Map<String, Timer> _paneTermWriteTimers = {};
  final Map<String, PaneSession> _paneSessions = {};
  final Set<String> _paneOpening = {};

  /// 焦点在哪一屏（新 pane 插在哪、焦点往哪移）。AI 绑定永远是首屏，
  /// 不跟着这里漂移（AGENTS.md R3）。
  String _activePaneForTab(String tabId) =>
      _tabPaneLayout[tabId]?.activeOrPrimary ?? tabId;

  PaneLayout _layoutForTab(String tabId) =>
      _tabPaneLayout.putIfAbsent(tabId, () => PaneLayout.single(tabId));

  PaneSession? _paneSessionFor(String paneId) => _paneSessions[paneId];
  DateTime _lastTermRecoveryAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const int _termWriteFlushMs = 16;
  static const int _termWriteMaxChars = 64 * 1024;
  static const int _chatOutputFlushMs = 200;
  static const int _chatOutputMaxChars = 8192;
  AIModelConfig? _currentModelConfig;
  final MenuController _modelMenuController = MenuController();
  bool _agentInitInFlight = true;
  bool _pendingModelSync = false;
  PageRoute<dynamic>? _subscribedRoute;

  // 终端设置
  double _terminalFontSize = 14; // P0-3: 默认终端字号从 13 改为 14
  int _terminalScrollback = 10000;

  // Markdown 预处理 & 内容分割缓存（避免每次 build 重复解析）
  final Map<String, String> _markdownCache = {};
  final Map<String, List<_ContentSegment>> _splitCache = {};
  final Map<String, List<MarkdownTableChunk>> _tableSplitCache = {};

  /// 单条回答的复制文本缓存（key = events 列表 identity + 正文）。
  ///
  /// 历史消息在流式期间会跟着列表一起重建；复制文本只依赖 events/正文，
  /// 每次重建都重新格式化全部事件是纯浪费（长回答上是明显的 build 耗时）。
  final Map<(Object, String), String> _answerCopyCache = {};

  /// 去重后的过程事件缓存（key = 原 events 列表 identity）。
  final Map<List<AgentEvent>, List<AgentEvent>> _dedupeCache = {};

  /// Agent 运行中按键门控的"已提示"标记（按 tab）：每轮运行只提示一次，
  /// 运行结束后移除，下一轮再敲键时重新提示。
  final Set<String> _agentKeyGateHinted = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadSettings(); // 先加载设置（含 maxSteps），确保 _initAgent 使用正确的 maxSteps
    _initAgent();
    // 重连的调度与业务重绑在 notifier 内完成；页面只接管 UI 副作用。
    // 页面销毁期间发生的重连不会丢失，重建后仍能收到后续事件。
    _reconnectSub = ref
        .read(tp.terminalProvider.notifier)
        .reconnectedTabIds
        .listen((tabId) {
      if (!mounted) return;
      final tab =
          ref.read(tp.terminalProvider).tabs.cast<tp.TerminalTab?>().firstWhere(
                (t) => t?.id == tabId,
                orElse: () => null,
              );
      if (tab != null) _onReconnected(tab);
    });
    // 页面持有 notifier 引用而非在 dispose 里读 ref：TerminalPage 按路由存在，
    // 同一时刻只有一个实例，直接占位注册，dispose 里按身份判断后释放，
    // 避免误清掉下一个页面的注册。在 dispose 中用 ref 会抛
    // "Cannot use ref after the widget was disposed"，中断后续资源回收。
    _agentNotifier = ref.read(agentProvider.notifier);
    _agentNotifier!.secretRequestHandler = _requestSecret;
    _agentNotifier!.localDirRequestHandler = _requestLocalDir;
    _agentNotifier!.interactiveInputRequestHandler = _requestInteractiveInput;
    // 延迟到帧构建完成后执行连接，避免在 build 阶段修改 provider 状态。
    // 无本地 PTY 的平台（Android/iOS）上 _connectLocalTerminal 自身直接返回，
    // 空态由 _buildEmptyConnectionsView 引导「新建连接」
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        if (widget.hostId != null) {
          _connectToHost();
        } else {
          _restoreOpenTabs();
        }
      }
    });
  }

  /// 存盘面板布局。方向只在桌面显式切换时写：移动端 `_updateMobilePositionForActive`
  /// 每帧按屏幕方向覆盖，存了也会在竖屏被改回 bottom。
  void _savePanelLayout({required bool savePosition}) {
    final tabId = _currentTabId;
    final width = _aiPanelWidthFor(tabId);
    // 没拖过就保持 null，下次启动仍然按设计稿的 436px 渲染。
    if (width != null) {
      _defaultAiPanelWidth = width;
      SettingsDao.set('aiPanelWidthV3', width);
    }
    if (!savePosition || _isMobile) return;
    final position = _aiPanelPositionFor(tabId);
    _defaultAiPanelPosition = position;
    SettingsDao.set('aiPanelPosition', position.name);
  }

  void _loadSettings() {
    try {
      final fontSize = SettingsDao.getCached('terminalFontSize');
      if (fontSize != null) {
        _terminalFontSize = (fontSize as num).toDouble();
      } else {
        // P0-3: 如果没有设置过，使用新的默认值 14
        _terminalFontSize = 14;
        SettingsDao.set('terminalFontSize', 14.0);
      }
    } catch (_) {
      _terminalFontSize = 14;
    }
    try {
      final scrollback = SettingsDao.getCached('terminalScrollback');
      if (scrollback is num && scrollback >= 1000) {
        _terminalScrollback = scrollback.toInt();
      }
    } catch (_) {}
    try {
      final sessionLog = SettingsDao.getCached('sessionLogEnabled');
      if (sessionLog is bool) _sessionLogEnabled = sessionLog;
    } catch (_) {}
    // P0-1: 加载 AI 面板可见性设置，默认收起
    try {
      final aiPanelVisible = SettingsDao.getCached('aiPanelVisible');
      if (aiPanelVisible != null) {
        _defaultAiPanelVisible = aiPanelVisible as bool;
      }
    } catch (_) {}
    // 方向：只有显式存过才覆盖默认值。
    // 存过 bottom 的老用户不能被新默认 right 翻回去，所以两边都要认。
    try {
      final resolved = resolveAiPanelLayout(
        storedPosition: SettingsDao.getCached('aiPanelPosition'),
        // 宽度已改为像素键 aiPanelWidth（见下），比例只用于方位解析，
        // 这里传默认值占位，结果丢弃。
        storedRatio: null,
        defaultPosition: _defaultAiPanelPosition.name,
        defaultRatio: 0.25,
        minRatio: _minPanelRatio,
        maxRatio: _maxPanelRatio,
      );
      _defaultAiPanelPosition = resolved.position == 'bottom'
          ? _AiPanelPosition.bottom
          : _AiPanelPosition.right;
    } catch (_) {}
    // 宽度：只认 V3 键（v4 之后用户亲手拖出来的像素宽）。旧键 aiPanelRatioV2
    // 里的 0.4 与 v4 前存下的 aiPanelWidthV2（最大可达 748）都会把面板撑到
    // 终端的一半以上，必须彻底忽略。
    try {
      final storedWidth = SettingsDao.getCached('aiPanelWidthV3');
      if (storedWidth is num) _defaultAiPanelWidth = storedWidth.toDouble();
    } catch (_) {}
    // 加载监控面板可见的 host 默认列表（每个 tab 可在会话内独立覆盖）
    try {
      final raw = SettingsDao.getCached('monitorVisibleHosts');
      if (raw is List) {
        _monitorDefaultVisibleHosts.addAll(raw.cast<String>());
      }
    } catch (_) {}
    // 加载 Agent 最大步骤数（需在 initAgent 之前加载）
    // 延迟到下一帧，避免在 widget tree build 期间修改 provider state
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(agentProvider.notifier).loadSettings();
    });
    // 监听当前 tab 的聊天滚动，控制"回到底部"按钮显示 & 自动滚动锁定。
    // 每个 tab 一个 controller，在 _chatControllerFor 创建时挂 listener。
  }

  /// 取某个 tab 的聊天滚动控制器；首次创建时挂上滚动监听。
  ScrollController _chatControllerFor(String tabId) {
    return _chatScrollControllers.putIfAbsent(tabId, () {
      final controller = ScrollController();
      controller.addListener(() => _onChatScroll(tabId, controller));
      return controller;
    });
  }

  void _onChatScroll(String tabId, ScrollController controller) {
    if (!controller.hasClients) return;
    final distanceFromBottom =
        controller.position.maxScrollExtent - controller.offset;
    final show = distanceFromBottom > 80;
    var auto = _tabAutoScroll[tabId] ?? true;
    // 用户往上拖（finger 向下、看更早内容）立即关自动滚动：
    // 流式期间每 150ms 就 jumpTo 回底部，若等"离底超过 120px"才关，
    // 用户的拖动会不断被拽回去，表现为"一直自动滑到底部"。
    // 程序化 jumpTo/animateTo 不会更新 userScrollDirection，不会误触发。
    if (distanceFromBottom > 8 &&
        controller.position.userScrollDirection == ScrollDirection.forward) {
      auto = false;
    }
    if (distanceFromBottom > 120) auto = false;
    if (distanceFromBottom <= 40) auto = true;
    // 滚动事件每帧都会触发：只有「回到底部」按钮的可见性真的变化时才重建。
    // 之前无条件 setState，移动端拖动滚动时整个页面（终端 + 所有 tab 工作区 +
    // 消息列表的全部可见项）每帧全量重建，直接导致滚动掉帧；桌面滚轮同样受益。
    final showChanged = show != (_tabShowScrollToBottom[tabId] ?? false);
    _tabShowScrollToBottom[tabId] = show;
    _tabAutoScroll[tabId] = auto;
    if (showChanged && tabId == _currentTabId && mounted) {
      setState(() {});
    }
  }

  Future<void> _initAgent() async {
    try {
      // 确保 provider 完成从 CredentialsStore 注入 apiKey（重启后 apiKey 来自安全存储）
      await ref.read(aiEndpointsProvider.notifier).loadEndpoints();
      final config = await AIModelSelectionService.resolveCurrent(
        endpoints: ref.read(aiEndpointsProvider),
      );
      if (config == null) return;
      _currentModelConfig = config;
      final aiProvider = AIService.create(config);
      ref.read(agentProvider.notifier).init(
            modelConfig: config,
            aiProvider: aiProvider,
          );
      if (mounted) setState(() {});
    } finally {
      _agentInitInFlight = false;
    }
  }

  /// 活跃 tab 的 Agent 是否忙碌（执行/启动/暂停/等待确认）。
  /// 只用 `AgentState.isRunning` 会漏掉 paused / waitingConfirm / 启动窗口，
  /// 此时切模型会重建引擎并取消任务。
  bool get _activeAgentBusy {
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab != null) {
      return ref.read(agentProvider.notifier).isRunningFor(tab.id);
    }
    return ref.read(agentProvider).isRunning;
  }

  /// 仅看 state 的忙碌判断，供 listener 用（不能在里面 ref.read notifier）
  bool _agentStateBusy(AgentState? s) =>
      s != null &&
      (s.isRunning ||
          s.status == AgentStatus.paused ||
          s.status == AgentStatus.waitingConfirm);

  /// 切换大模型。选择会持久化，但配置里没有「默认模型」这个概念。
  void _switchModel(AIModelConfig model) {
    _currentModelConfig = model;
    AIModelSelectionService.saveSelectedModel(model.id);
    final aiProvider = AIService.create(model);
    ref.read(agentProvider.notifier).init(
          modelConfig: model,
          aiProvider: aiProvider,
        );
    setState(() {});
  }

  /// 应用「端点 + 模型」选择：解析该模型上次的档位（或默认 medium）后重建引擎。
  void _applyModelChoice(AIModelChoice choice, {AIReasoningTier? tier}) {
    if (_activeAgentBusy) {
      _showGoalHint(AppLocalizations.of(context)!.terminalModelLockedRunning);
      return;
    }
    final resolvedTier = tier ??
        choice.model.resolveReasoningTier(
            AIModelSelectionService.tierFor(choice.modelId));
    final config = AIModelConfig.fromEndpoint(
      endpoint: choice.endpoint,
      model: choice.model,
      tier: resolvedTier,
    );
    if (resolvedTier != null) {
      AIModelSelectionService.saveReasoningTier(
          choice.modelId, resolvedTier.level);
    }
    _switchModel(config);
  }

  /// 只切思考档位，模型不变。
  void _applyReasoningTier(AIReasoningTier tier) {
    if (_activeAgentBusy) {
      _showGoalHint(AppLocalizations.of(context)!.terminalModelLockedRunning);
      return;
    }
    final current =
        ref.read(agentProvider.notifier).modelConfig ?? _currentModelConfig;
    if (current == null) return;
    final choice = AIModelSelectionService.findChoice(
        ref.read(aiEndpointsProvider), current.id);
    if (choice == null) return;
    final config = AIModelConfig.fromEndpoint(
      endpoint: choice.endpoint,
      model: choice.model,
      tier: tier,
    );
    AIModelSelectionService.saveReasoningTier(choice.modelId, tier.level);
    _switchModel(config);
  }

  /// 设置页保存端点后同步当前 host：非运行态立即重建，运行态延后到任务结束。
  void _scheduleModelSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncModelWithEndpoints(ref.read(aiEndpointsProvider));
    });
  }

  void _syncModelWithEndpoints(List<AIEndpoint> endpoints) {
    if (_agentInitInFlight || endpoints.isEmpty) return;
    if (_activeAgentBusy) {
      _pendingModelSync = true;
      return;
    }
    _pendingModelSync = false;

    final current =
        ref.read(agentProvider.notifier).modelConfig ?? _currentModelConfig;
    var choice = current == null
        ? null
        : AIModelSelectionService.findChoice(endpoints, current.id);
    var tierLevel =
        choice == null ? null : AIModelSelectionService.tierFor(choice.modelId);

    if (choice == null) {
      final selectedId = AIModelSelectionService.selectedModelId;
      choice = selectedId == null
          ? null
          : AIModelSelectionService.findChoice(endpoints, selectedId);
      final all = AIModelSelectionService.allChoices(endpoints);
      if (choice == null && all.isNotEmpty) {
        choice = all.first;
        AIModelSelectionService.saveSelectedModel(choice.modelId);
      }
      if (choice == null) return;
      tierLevel = AIModelSelectionService.tierFor(choice.modelId);
    }

    final tier = choice.model.resolveReasoningTier(tierLevel);
    final endpoint = choice.endpoint;
    final maxTokens = choice.model.maxTokens <= 0
        ? kDefaultMaxOutputTokens
        : choice.model.maxTokens;
    final effort =
        tier != null && tier.sendsParameter ? tier.apiValue.trim() : null;
    final unchanged = current != null &&
        current.id == choice.model.id &&
        current.endpointId == endpoint.id &&
        current.baseUrl == endpoint.baseUrl &&
        current.apiKey == endpoint.apiKey &&
        current.modelName == choice.model.modelName &&
        current.temperature == choice.model.temperature &&
        current.maxTokens == maxTokens &&
        current.contextWindow == choice.model.contextWindow &&
        current.supportsFunctionCalling ==
            choice.model.supportsFunctionCalling &&
        current.fallbackModelId == choice.model.fallbackModelId &&
        current.reasoningEffort == effort &&
        current.reasoningLabel == tier?.label;
    if (unchanged) return;

    final config = AIModelConfig.fromEndpoint(
      endpoint: endpoint,
      model: choice.model,
      tier: tier,
    );
    if (tier != null) {
      AIModelSelectionService.saveReasoningTier(choice.modelId, tier.level);
    }
    _switchModel(config);
  }

  Future<void> _connectToHost() async {
    final host = ref.read(hostsProvider.notifier).getHostById(widget.hostId!);
    if (host == null) {
      setState(() => _placeholderError = L10n.str.terminalHostNotFound);
      return;
    }
    await _openHostTab(host);
  }

  /// 在新标签里连接服务器：先把界面切到新标签，再建连。
  ///
  /// 顺序是关键。以前等 connect 返回才切标签，期间画面还停在旧服务器上，
  /// 顶栏和输入框却已经指向新标签——两边对不上，看起来像卡住了。
  Future<void> _openHostTab(HostConfig host) async {
    final notifier = ref.read(tp.terminalProvider.notifier);
    final tab = notifier.registerTab(host);
    _switchToTab(tab);

    // 把视图实测列数交给 pty，shell 第一条提示符与连接横幅才不会按 80 列打
    // （与本地终端同一处理，原因见 connectLocalTab）。
    final term = _tabTerminals[tab.id];
    await _awaitViewportLayout(term);
    final connected =
        await notifier.connectTab(tab, host,
            columns: term?.viewWidth, rows: term?.viewHeight);
    if (connected == null || !mounted) return;

    // SSH 连接成功后设置 executor（R3：显式传 tab.hostId，避免用 activeHostId 顶替）
    ref.read(agentProvider.notifier).setExecutor(connected.service,
        hostId: connected.hostId, tabId: connected.id);
    // 过渡视图期间终端还没参与布局，尺寸要等真正渲染后再同步一次
    if (connected.id == _currentTabId) _scheduleSizeSync(connected);
  }

  /// 冷启动恢复上次打开的 SSH 标签。
  ///
  /// 注册全部标签后再逐个建连：先让顶栏把标签都画出来，用户立刻能看到
  /// 「哪几个在连」，而不是等第一台连上才有画面。任一标签连不上不影响其余
  /// （失败状态由 tab.status 承担，页面上是失败卡 + 手动重连）。
  Future<void> _restoreOpenTabs() async {
    final saved = tp.TerminalNotifier.readOpenTabsToRestore();
    if (saved.hostIds.isEmpty) {
      await _connectLocalTerminal();
      return;
    }
    final notifier = ref.read(tp.terminalProvider.notifier);
    final hostsNotifier = ref.read(hostsProvider.notifier);
    final opened = <tp.TerminalTab>[];
    for (final hostId in saved.hostIds) {
      final host = hostsNotifier.getHostById(hostId);
      // 主机已删除：跳过。落盘记录里保留该 hostId，用户恢复配置后还能回来
      if (host == null) continue;
      opened.add(notifier.registerTab(host));
    }
    if (opened.isEmpty) {
      await _connectLocalTerminal();
      return;
    }
    final activeIndex = saved.activeIndex.clamp(0, opened.length - 1);
    _switchToTab(opened[activeIndex]);
    notifier.activateTabForRestore(opened[activeIndex].id);
    // 只有当前可见的终端参与过布局，读得到实测列数；后台标签的 Terminal 还没
    // 渲染，退回 80×24，切过去时由 _scheduleSizeSync 补一次 resize。
    final activeTerm = _tabTerminals[opened[activeIndex].id];
    await _awaitViewportLayout(activeTerm);
    for (final tab in opened) {
      if (!mounted) return;
      final host = hostsNotifier.getHostById(tab.hostId);
      if (host == null) continue;
      // 后台标签的页面侧监听原先只靠下一帧 _buildTabWorkspaces 兜底挂上，而息屏时
      // endOfFrame 迟迟不来（见 _awaitViewportLayout）——帧没落，建连那一段就静默没了。
      _ensureTabTerminal(tab);
      final useMeasured = tab.id == opened[activeIndex].id;
      final connected = await notifier.connectTab(tab, host,
          columns: useMeasured ? activeTerm?.viewWidth : null,
          rows: useMeasured ? activeTerm?.viewHeight : null);
      if (connected == null || !mounted) continue;
      ref.read(agentProvider.notifier).setExecutor(connected.service,
          hostId: connected.hostId, tabId: connected.id);
      if (connected.id == _currentTabId) _scheduleSizeSync(connected);
    }
  }

  /// 连接本地终端
  Future<void> _connectLocalTerminal() async {
    // 平台没有本地 PTY（Android/iOS）时 registerLocalTab 返回 null，
    // 由空态引导视图接管（见 _buildConnectionPlaceholder）
    final notifier = ref.read(tp.terminalProvider.notifier);
    final tab = notifier.registerLocalTab();
    if (tab == null) return;
    _switchToTab(tab);

    // 把视图实测的可视区尺寸交给 PTY，shell 的第一条提示符才不会按 80 列打
    // （原因见 connectLocalTab）。
    final term = _tabTerminals[tab.id];
    await _awaitViewportLayout(term);
    final connected = await notifier.connectLocalTab(tab,
        columns: term?.viewWidth, rows: term?.viewHeight);
    if (connected == null || !mounted) return;

    // 本地终端连接成功后立即设置 executor，使 Agent 模式可用
    ref.read(agentProvider.notifier).setExecutor(connected.localService,
        hostId: connected.hostId, tabId: connected.id);
    if (connected.id == _currentTabId) _scheduleSizeSync(connected);
  }

  /// 绑定某个 tab 自己的 Terminal：输入/尺寸写回该 tab 的 service，输出写入它的缓冲。
  StreamSubscription<String> _setupTerminalListener(
      tp.TerminalTab tab, Terminal term) {
    term.onOutput = (data) {
      // 建连仍在飞行中时不要另起一次重连：连接池按 tabId 去重，
      // 但两次 status 写入会互相覆盖，界面可能永远停在过渡态
      if (!tab.isConnected) {
        if (tab.isConnecting) return;
        if (tab.id == _currentTabId) _reconnect();
        return;
      }
      // Agent 运行中禁止直接向 PTY 敲键：用户按键会和 Agent 的命令/确认应答
      // 抢同一条 stdin，把答案吃掉或插进半条命令。补充指令走 AI 输入框，
      // 确认提示走弹窗桥接 —— 桥接的 stdin 写入走 service 内部 API，
      // 不经过 term.onOutput，不受此门控影响。
      if (ref.read(agentProvider.notifier).isRunningFor(tab.id)) {
        if (_agentKeyGateHinted.add(tab.id) && mounted) {
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(
                  UiText.t('Agent 执行中，补充指令请用输入框',
                      'Agent is running. Use the chat input for extra instructions.'),
                  style: const TextStyle(fontSize: fSmall)),
              duration: const Duration(seconds: 2),
            ),
          );
        }
        return;
      }
      _agentKeyGateHinted.remove(tab.id);
      // 粘滞修饰键：底部快捷栏点了 Ctrl/Shift/Alt 后，把接下来这一个普通字符
      // 编码成组合键字节，然后复位。只对单字符可见输入生效——控制字符（方向键
      // 等已是 ESC 序列）、多字上屏/粘贴原样放行，避免被误编码。
      final mods = _tabStickyMods[tab.id];
      if (mods != null && mods.any) {
        final encoded = encodeWithModifiers(data, mods);
        if (encoded != null) {
          _tabStickyMods.remove(tab.id);
          if (mounted) setState(() {});
          _tabCommandTrackers[tab.id]?.onInput(encoded, currentInputLine: () {
            _flushTermWrite(tab.id);
            return currentInputLineOf(term);
          });
          if (tab.isLocal) {
            tab.localService?.writeToTerminal(encoded);
          } else {
            tab.service?.writeToTerminal(encoded);
          }
          return;
        }
      }
      _tabCommandTrackers[tab.id]?.onInput(data, currentInputLine: () {
        // 刚敲的字符其回显可能还躺在批处理缓冲里（最多 16ms），不先落进
        // buffer 就会读到半条命令。闭包只在回车时执行，不影响按键热路径。
        _flushTermWrite(tab.id);
        return currentInputLineOf(term);
      });
      if (tab.isLocal) {
        tab.localService?.writeToTerminal(data);
      } else {
        tab.service?.writeToTerminal(data);
      }
    };
    term.onResize = (width, height, pixelWidth, pixelHeight) {
      // 横幅按建连时的列数打一次，切窄后 reflow 会把框拆散（右竖线掉行）。这里赶在
      // resize 的 reflow 之前按新列数把那一块重画掉，详见 banner_rebuild.dart。
      final bannerRenderer = tab.service?.bannerRenderer;
      if (bannerRenderer != null) {
        rebuildBannerBlock(term, columns: width, render: bannerRenderer);
      }
      _schedulePtyResize(tab.id, (w, h) {
        if (tab.isLocal) {
          tab.localService?.resize(w, h);
        } else {
          tab.service?.resize(w, h);
        }
      }, width, height);
    };
    // xterm 4.0.0 的循环缓冲在滚动回卷时可能越界（见 agent.log 里的 RangeError）。
    // 一次写坏后 Buffer 的行数和循环缓冲会失配，之后每帧 paint 都会再崩一次，
    // 所以这里就地恢复：清掉滚动历史让索引重新对齐，并做 5s 冷却避免刷屏。
    // 输出先入帧级批处理缓冲：逐 chunk 直写会让每个 PTY/SSH 包都触发一次
    // VT 解析 + markNeedsLayout + 全视口重绘，大输出时 CPU/GPU 直接打满。
    return tab.outputController.stream.listen((data) {
      _bufferTermWrite(tab.id, data);
      _sessionRecorders[tab.id]?.write(data);
      _tabCommandTrackers[tab.id]?.onOutput(data);
    });
  }

  /// 终端显示路径批处理：最多每 16ms（约一帧）或 64KB 合并写入一次。
  ///
  /// 键既可以是 tabId（首屏）也可以是 paneId（额外屏，形如 `tab#p1`）：
  /// 首屏 id 不含 `#p`，据此分流到两套缓冲，避免分屏输出跟主屏互相挤批。
  void _bufferTermWrite(String id, String data) {
    final buffers =
        _isPaneId(id) ? _paneTermWriteBuffers : _tabTermWriteBuffers;
    final buffer = buffers.putIfAbsent(id, StringBuffer.new)..write(data);
    if (buffer.length >= _termWriteMaxChars) {
      _flushTermWrite(id);
      return;
    }
    final timers = _isPaneId(id) ? _paneTermWriteTimers : _tabTermWriteTimers;
    timers[id] ??= Timer(
      const Duration(milliseconds: _termWriteFlushMs),
      () => _flushTermWrite(id),
    );
  }

  static bool _isPaneId(String id) => id.contains('#p');

  void _flushTermWrite(String id) {
    (_isPaneId(id) ? _paneTermWriteTimers : _tabTermWriteTimers)
        .remove(id)
        ?.cancel();
    final buffer =
        (_isPaneId(id) ? _paneTermWriteBuffers : _tabTermWriteBuffers)
            .remove(id);
    if (buffer == null || buffer.isEmpty) return;
    final term = _isPaneId(id) ? _paneTerminals[id] : _tabTerminals[id];
    if (term == null) return;
    try {
      term.write(buffer.toString());
    } catch (e) {
      final now = DateTime.now();
      if (now.difference(_lastTermRecoveryAt).inSeconds >= 5) {
        _lastTermRecoveryAt = now;
        agentLogger.warn('Terminal', '写入异常，清空滚动历史以恢复: $e');
        try {
          term.buffer.clearScrollback();
        } catch (_) {}
      }
    }
  }

  void _discardTermWrite(String id) {
    final isPane = _isPaneId(id);
    (isPane ? _paneTermWriteTimers : _tabTermWriteTimers).remove(id)?.cancel();
    (isPane ? _paneTermWriteBuffers : _tabTermWriteBuffers).remove(id);
  }

  // ==================== 分屏（文档 §4 方案 B）====================
  //
  // 路由规则：第一个 pane 就是标签本身 —— 它的 service、executor 绑定、AI 面板
  // 全挂在 tabId 上，一律不动，所以 AI 的命令天然只落在这屏。额外 pane 各开自己
  // 的会话（本地 PTY / 同一条 SSH 连接上的第二条 shell），是纯用户终端：永不注册
  // executor，AI 绝不写入它。绑定也不随焦点漂移（AGENTS.md R3）。

  tp.TerminalTab? _tabById(String tabId) => ref
      .read(tp.terminalProvider)
      .tabs
      .cast<tp.TerminalTab?>()
      .firstWhere((t) => t?.id == tabId, orElse: () => null);

  /// pane id 形如 `<tabId>#p1`；首屏 id 就是 tabId（无后缀）
  static String _tabIdOfPaneId(String paneId) {
    final i = paneId.lastIndexOf('#p');
    return i < 0 ? paneId : paneId.substring(0, i);
  }

  /// pane 是否还在该标签的布局里（建会话是异步的，回来时可能已被关掉）
  bool _paneExists(String tabId, String paneId) {
    final layout = _tabPaneLayout[tabId];
    return layout != null && layout.indexOf(paneId) >= 0;
  }

  /// 额外 pane 自己的 Terminal（含 OSC 133 块跟踪与命令捕获）。
  /// build 期间调用，只写页面私有的 map，不 setState。
  Terminal _ensurePaneTerminal(String tabId, String paneId) {
    final existing = _paneTerminals[paneId];
    if (existing != null) return existing;
    final term = Terminal(maxLines: _terminalScrollback);
    _paneTerminals[paneId] = term;
    final blockTracker = TerminalBlockTracker(terminal: term);
    _tabBlockTrackers[paneId] = blockTracker;
    term.onPrivateOSC = blockTracker.onPrivateOsc;
    final hostId = _tabById(tabId)?.hostId ?? 'local';
    _tabCommandTrackers[paneId] = CommandTracker(
      onCommand: (command) => CommandHistoryDao.record(command, hostId: hostId),
    );
    return term;
  }

  /// 为额外 pane 打开（或补开）会话通道并双向绑定。
  ///
  /// 三条收尾路径都必须释放：建会话失败、期间 pane 被关、期间页面被销毁 ——
  /// 谁创建谁释放（R2），否则本地会留下孤儿 PTY 进程。
  Future<void> _ensurePaneSession(String tabId, String paneId) async {
    final existing = _paneSessions[paneId];
    if (existing != null) {
      if (existing.isConnected) return;
      // 主连接重连过：旧 shell 随 client 一起废了，补开一条，
      // 否则这一屏看着还在、敲键却毫无反应。
      _paneOutputSubscriptions.remove(paneId)?.cancel();
      existing.close();
      _paneSessions.remove(paneId);
      _discardTermWrite(paneId);
      _forgetPtyResize(paneId);
    }
    if (_paneOpening.contains(paneId)) return;
    final tab = _tabById(tabId);
    if (tab == null) return;
    final isLocal = tab.isLocal;
    final client = tab.service?.client;
    final encoding = tab.service?.config.encoding ?? 'utf-8';
    if (!isLocal && client == null) {
      _paneHint(
          paneId,
          UiText.t('SSH 连接未就绪，重连后点这一屏重试',
              'SSH is not ready — reconnect, then retry this pane'));
      return;
    }
    _paneOpening.add(paneId);
    PaneSession? session;
    // 开 shell 之前先把 Terminal 建出来并等它完成一次布局，才能读到这一屏实测的
    // 可视区尺寸。分屏刚切开时宽度由比例决定，按 PTY 默认的 80 列起算会让 shell
    // 的换行推算停在一个从没存在过的宽度上（原因见 connectLocalTab）。
    //
    // SSH 也必须传：xterm 只在算出的视口尺寸真的变了才回调 onResize
    // （RenderTerminal._updateViewportSize），补开时尺寸与首开相同 → onResize
    // 不会补发，这一屏的 shell 会一直按错宽度换行。tab 侧靠 _scheduleSizeSync
    // 兜底，而它只管当前 tab 的首屏，管不到额外 pane。
    final paneTerm = _ensurePaneTerminal(tabId, paneId);
    await _awaitViewportLayout(paneTerm);
    try {
      session = isLocal
          ? await LocalPaneSession.start(
              columns: paneTerm.viewWidth, rows: paneTerm.viewHeight)
          : await SshPaneSession.open(client!,
              encoding: encoding,
              columns: paneTerm.viewWidth,
              rows: paneTerm.viewHeight);
    } catch (e) {
      session?.close();
      session = null;
      agentLogger.warn('Pane', '打开分屏会话失败: $e');
    } finally {
      _paneOpening.remove(paneId);
    }
    // await 之后重新确认：pane 可能已被关、页面可能已销毁（R1）
    if (!mounted || !_paneExists(tabId, paneId)) {
      session?.close();
      return;
    }
    // SSH 的 client 可能在这一次 await 期间被换掉（掉线→重连）。此时拿到的
    // shell 挂在已关闭的旧连接上：注册进去就是一屏「看着在、敲键没反应」。
    // 掉线时 `_invalidatePaneSessions` 还看不到这条尚未登记的会话，所以只能
    // 在这里按身份比一次。
    if (!isLocal && !identical(client, _tabById(tabId)?.service?.client)) {
      session?.close();
      // 换掉 client 的那次重连可能正好也在这次 await 期间完成，于是重连回调里
      // 的补开被 `_paneOpening` 挡掉了。这里用新 client 再跑一次，否则这一屏
      // 只能等用户手点重开 —— 与「重连后自动补开」的约定不符。
      unawaited(_ensurePaneSession(tabId, paneId));
      return;
    }
    if (session == null) {
      _paneHint(
          paneId,
          isLocal
              ? UiText.t('本地终端启动失败', 'Local terminal failed to start')
              : UiText.t('这一屏的会话打开失败', 'This pane failed to open a session'));
      return;
    }
    _paneSessions[paneId] = session;
    final term = _ensurePaneTerminal(tabId, paneId);
    term.write('\x1b[2J\x1b[H');
    _bindPaneChannel(tabId, paneId, term, session);
    setState(() {});
  }

  void _bindPaneChannel(
      String tabId, String paneId, Terminal term, PaneSession session) {
    _paneOutputSubscriptions.remove(paneId)?.cancel();
    term.onOutput = (data) {
      _tabCommandTrackers[paneId]?.onInput(data, currentInputLine: () {
        _flushTermWrite(paneId);
        return currentInputLineOf(term);
      });
      session.writeToTerminal(data);
    };
    term.onResize = (width, height, _, __) =>
        _schedulePtyResize(paneId, (w, h) => session.resize(w, h), width, height);
    _paneOutputSubscriptions[paneId] = session.output.listen(
      (data) => _bufferTermWrite(paneId, data),
      // 通道自己关了（shell 退出 / 主机侧断链 / 主连接作废）：留一行提示，
      // 并把会话从表里摘掉 —— 底部重开条只在「表里没有会话」时出现，留着这条
      // 死对象等于把这一屏永久锁死（点不动也重不开）。
      onDone: () {
        if (!_paneExists(tabId, paneId)) return;
        if (_paneSessions[paneId] != session) return;
        _paneSessions.remove(paneId);
        _discardTermWrite(paneId);
        // 会话没了，尺寸基线也得跟着丢：否则补开时同尺寸的 onResize 会被
        // 「已发过」挡掉，新 shell 停在 xterm 从没采用过的宽度上。
        _forgetPtyResize(paneId);
        term.write('\r\n\x1b[90m'
            '${UiText.t('[会话已结束]', '[session ended]')}'
            '\x1b[0m\r\n');
        setState(() {});
      },
    );
  }

  void _paneHint(String paneId, String message) {
    final tabId = _tabIdOfPaneId(paneId);
    if (!_paneExists(tabId, paneId)) return;
    _ensurePaneTerminal(tabId, paneId).write('\r\n\x1b[31m$message\x1b[0m\r\n');
    setState(() {});
  }

  void _splitPane(String tabId, SplitDirection direction) {
    final current = _layoutForTab(tabId);
    final result = splitAfter(current, afterPaneId: _activePaneForTab(tabId));
    if (result == null) {
      _showOperationMessage(
        L10n.str.ut_ab07d88b41(PaneLayout.maxPanes),
        isError: true,
      );
      return;
    }
    // 同一方向连续切是 iTerm2 的习惯；换方向时整体重排，不做嵌套树
    var layout = result.layout;
    if (layout.isSplit && layout.direction != direction) {
      layout = setDirection(layout, direction);
    }
    _tabPaneLayout[tabId] = layout;
    _ensurePaneTerminal(tabId, result.newPaneId);
    setState(() {});
    unawaited(_ensurePaneSession(tabId, result.newPaneId));
  }

  /// 关掉一屏。
  ///
  /// 首屏在有其它屏时不许单独关：AI 绑的就是首屏那条会话，关掉它会让 AI 的
  /// 输出「没有画面」——比取消任务更糟（文档 §4：宁可取消也不能悄悄迁移）。
  /// 要收掉这一屏请关标签，那条路径已有 removeTab → 取消运行中任务。
  void _closePane(String tabId, String paneId) {
    final layout = _layoutForTab(tabId);
    if (!layout.isSplit) return;
    if (paneId == layout.primaryPaneId) {
      _showOperationMessage(
          UiText.t('这一屏绑定了 AI，不能单独关掉；请直接关闭标签',
              'This pane is bound to the AI and cannot be closed alone; close the tab instead'),
          isError: true);
      return;
    }
    _tabPaneLayout[tabId] = closePane(layout, paneId);
    _disposePane(paneId);
    setState(() {});
  }

  void _focusPaneNeighbor(String tabId, bool forward) {
    final layout = _layoutForTab(tabId);
    final next =
        neighborPane(layout, _activePaneForTab(tabId), forward: forward);
    if (next == null) return; // 到边界不动：绕圈会让用户以为终端吞了键
    _tabPaneLayout[tabId] = setActive(layout, next);
    setState(() {});
  }

  /// 键盘焦点落到某一屏。setState 是必须的：`active` 决定 Windows 原生 IME
  /// 的唯一投递目标，不跟着真实焦点走会把中文送进另一屏。
  void _setPaneFocus(String tabId, String paneId) {
    final layout = _tabPaneLayout[tabId];
    if (layout == null || !layout.isSplit) return;
    if (layout.activeOrPrimary == paneId) return; // 未变则不重建（避免回环）
    _tabPaneLayout[tabId] = setActive(layout, paneId);
    setState(() {});
  }

  void _dragPaneDivider(
      tp.TerminalTab tab, int index, double delta, double extent) {
    if (extent <= 0) return;
    final layout = _layoutForTab(tab.id);
    _tabPaneLayout[tab.id] = dragDivider(layout, index, delta / extent);
    setState(() {});
  }

  void _disposePane(String paneId) {
    _paneOutputSubscriptions.remove(paneId)?.cancel();
    _discardTermWrite(paneId);
    _forgetPtyResize(paneId);
    _paneSessions.remove(paneId)?.close();
    _paneOpening.remove(paneId);
    _tabBlockTrackers.remove(paneId)?.dispose();
    _tabCommandTrackers.remove(paneId);
    _paneTerminals.remove(paneId);
  }

  /// 关掉标签：清掉它的所有额外 pane（首屏由 tab 自己的清理路径负责）
  void _disposeTabPanes(String tabId) {
    final layout = _tabPaneLayout.remove(tabId);
    if (layout == null) return;
    for (final paneId in layout.paneIds) {
      if (paneId != tabId) _disposePane(paneId);
    }
  }

  /// 主连接掉线：额外 pane 的 shell 挂在同一个 client 上，一起作废。
  /// 布局保留 —— 用户重连后点那一屏会自动补开，滚动内容也不丢。
  void _invalidatePaneSessions(String tabId) {
    if (!mounted) return;
    final layout = _tabPaneLayout[tabId];
    if (layout == null || !layout.isSplit) return;
    var changed = false;
    for (final paneId in layout.paneIds) {
      final session = _paneSessions.remove(paneId);
      if (session == null) continue;
      _paneOutputSubscriptions.remove(paneId)?.cancel();
      session.close();
      _discardTermWrite(paneId);
      _forgetPtyResize(paneId);
      changed = true;
    }
    if (changed) setState(() {});
  }

  /// 重连成功后把额外 pane 的会话补开回来。
  ///
  /// 覆盖两种空洞：掉线时作废的、以及首连还没就绪所以压根没开成的。
  /// `_ensurePaneSession` 自己会跳过「已有活会话」和「正在开」，重复调用安全。
  void _reopenPaneSessions(tp.TerminalTab tab) {
    final layout = _tabPaneLayout[tab.id];
    if (layout == null || !layout.isSplit) return;
    for (final paneId in layout.paneIds) {
      if (paneId == tab.id) continue;
      unawaited(_ensurePaneSession(tab.id, paneId));
    }
  }

  /// 一屏 = 一个 TerminalView + 归属徽标 +（额外屏）会话不可用时的重开入口。
  ///
  /// 徽标是分屏的核心交代：用户必须一眼看出「AI 在那一屏干活」「这一屏只是我
  /// 自己的 shell」，否则共享会话的 AI 输出会像是凭空出现在别的屏。
  Widget _buildPaneView(tp.TerminalTab tab, String paneId,
      {required bool isActive}) {
    final isPrimary = paneId == tab.id;
    final layout = _layoutForTab(tab.id);
    final term = isPrimary
        ? (_tabTerminals[tab.id] ?? _terminal)
        : _ensurePaneTerminal(tab.id, paneId);
    final session = isPrimary ? null : _paneSessions[paneId];
    final tc = ThemeColors.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        // RepaintBoundary：xterm 的 TerminalView 内部没有自己的合成层，终端
        // 输出 / 光标闪烁 / 尺寸变化会把重绘冒泡到整页（顶栏 + Agent 面板
        // 整块重画）。单独切一层后，拖动分隔条时每帧只重绘终端这一块。
        RepaintBoundary(
          child: term_widget.TerminalView(
            terminal: term,
            blockTracker: _tabBlockTrackers[paneId],
            fontSize: _terminalFontSize,
            paletteId: ref.watch(
                settingsProvider.select((s) => s['terminalPalette'] as String?)),
            keymap: TerminalKeymap.fromSettings(ref.watch(
                settingsProvider.select((s) => s['terminalKeybindings']))),
            active: isActive,
            isLocal: tab.isLocal,
            copyOnSelect: ref.watch(settingsProvider
                .select((s) => s['terminalCopyOnSelect'] != false)),
            onCommandPalette: _showCommandPalette,
            onFontSizeChanged: (size) {
              final clamped = size.clamp(10.0, 24.0);
              setState(() => _terminalFontSize = clamped);
              // 同步给 settingsProvider：顶栏外观浮层的字号读数才不会停在旧值
              ref
                  .read(settingsProvider.notifier)
                  .setSetting('terminalFontSize', clamped);
            },
            onMenuIntent: (intent, text) =>
                _handleTerminalMenuIntent(tab, intent, text, paneId: paneId),
            onSend: (command) {
              if (isPrimary) {
                if (tab.isLocal) {
                  tab.localService?.execute(command);
                } else {
                  tab.service?.execute(command);
                }
              } else {
                _paneSessionFor(paneId)?.writeToTerminal('$command\r');
              }
            },
            panes: TerminalPaneActions(
              paneId: paneId,
              isPrimary: isPrimary,
              isSplit: layout.isSplit,
              canSplit: layout.canSplit,
              onSplit: (direction) => _splitPane(tab.id, direction),
              onClose: () => _closePane(tab.id, paneId),
              onFocusNeighbor: (forward) => _focusPaneNeighbor(tab.id, forward),
              onFocus: () => _setPaneFocus(tab.id, paneId),
            ),
          ),
        ),
        if (layout.isSplit)
          Positioned(
            top: 6,
            right: 10,
            child: _buildPaneBadge(
              label: isPrimary
                  ? UiText.t('AI 会话', 'AI session')
                  : UiText.t('本地 shell', 'Local shell'),
              color: isPrimary ? tc.agentGreen : tc.textMuted,
            ),
          ),
        if (!isPrimary && session == null)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: _buildPaneRetryBar(tab.id, paneId),
          ),
      ],
    );
  }

  Widget _buildPaneBadge({required String label, required Color color}) {
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(rXSmall),
          border: Border.all(color: color.withValues(alpha: 0.5)),
        ),
        child: Text(label,
            style: TextStyle(fontSize: fMicro, color: color, height: 1.2)),
      ),
    );
  }

  Widget _buildPaneRetryBar(String tabId, String paneId) {
    final tc = ThemeColors.of(context);
    return Container(
      color: tc.cardElevated.withValues(alpha: 0.92),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 14, color: tc.warn),
          const SizedBox(width: 6),
          Expanded(
            child: Text(UiText.t('这一屏的会话已断开', 'This pane\'s session ended'),
                style: TextStyle(fontSize: fMicro, color: tc.textSub)),
          ),
          TextButton(
            onPressed: () => _ensurePaneSession(tabId, paneId),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 22),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(UiText.t('重开这一屏', 'Reopen pane'),
                style: const TextStyle(fontSize: fMicro)),
          ),
        ],
      ),
    );
  }

  /// 终端区：未分屏就是一屏；分屏按方向平铺 + 可拖分隔条。
  ///
  /// 用 Expanded(flex:) 而非按占比算宽度：flex 由布局引擎保证「分完且不重叠」，
  /// 浮点比例直接换宽度会留 0.5px 缝，且 flex 最小为 1 = 任何 pane 都不会被压没。
  Widget _buildTerminalArea(tp.TerminalTab tab, {required bool isActive}) {
    final layout = _layoutForTab(tab.id);
    if (!layout.isSplit) {
      return _buildPaneView(tab, tab.id, isActive: isActive);
    }
    final flex = ratiosToFlex(layout.ratios);
    return LayoutBuilder(builder: (context, constraints) {
      final isRow = layout.direction.isSideBySide;
      final extent = isRow ? constraints.maxWidth : constraints.maxHeight;
      final children = <Widget>[];
      for (var i = 0; i < layout.paneIds.length; i++) {
        if (i > 0) {
          children.add(_buildPaneDivider(tab, i, isRow, extent));
        }
        final paneId = layout.paneIds[i];
        children.add(Expanded(
          key: ValueKey('pane-$paneId'),
          flex: flex[i],
          child: _buildPaneView(
            tab,
            paneId,
            isActive: isActive && layout.activeOrPrimary == paneId,
          ),
        ));
      }
      return Flex(
        direction: isRow ? Axis.horizontal : Axis.vertical,
        children: children,
      );
    });
  }

  Widget _buildPaneDivider(
      tp.TerminalTab tab, int index, bool isRow, double extent) {
    final tc = ThemeColors.of(context);
    return MouseRegion(
      cursor: isRow
          ? SystemMouseCursors.resizeColumn
          : SystemMouseCursors.resizeRow,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (d) => _dragPaneDivider(
            tab, index, isRow ? d.delta.dx : d.delta.dy, extent),
        // 与 _panelDivider（AI 面板/SFTP 分隔条）同一画法：热区 5px，
        // 可见线只有 1px 实心 —— 粗色块是旧样式，分屏界线要保持细线一致。
        child: SizedBox(
          width: isRow ? 5 : double.infinity,
          height: isRow ? double.infinity : 5,
          child: Center(
            child: Container(
              width: isRow ? 1 : double.infinity,
              height: isRow ? double.infinity : 1,
              color: tc.border,
            ),
          ),
        ),
      ),
    );
  }

  /// 确保某个 tab 有独立的 Terminal 和常驻输出订阅。切换 tab 不再取消/重建。
  void _ensureTabTerminal(tp.TerminalTab tab) {
    final isCurrent = tab.id == _currentTabId;
    final existing = _tabTerminals[tab.id];
    if (existing != null) {
      if (isCurrent) _terminal = existing;
      return;
    }
    final term = Terminal(maxLines: _terminalScrollback);
    _tabTerminals[tab.id] = term;
    if (isCurrent) _terminal = term;
    if (_sessionLogEnabled) {
      final recorder = SessionRecorder(label: tab.title);
      _sessionRecorders[tab.id] = recorder;
      recorder.start();
    }
    _tabCommandTrackers[tab.id] = CommandTracker(
      onCommand: (command) =>
          CommandHistoryDao.record(command, hostId: tab.hostId),
    );
    // xterm 不认识 OSC 133，但会把不认识的 OSC 转交给 onPrivateOSC：
    // 装了 shell 集成的会话据此把「命令 + 它的输出」切成块。
    final blockTracker = TerminalBlockTracker(terminal: term);
    _tabBlockTrackers[tab.id] = blockTracker;
    term.onPrivateOSC = blockTracker.onPrivateOsc;
    _tabOutputSubscriptions[tab.id] = _setupTerminalListener(tab, term);
    _tabChatOutputSubscriptions[tab.id] =
        tab.outputController.stream.listen((data) {
      if (tab.id == _currentTabId && mounted) {
        _bufferChatOutput(tab.id, data);
      }
    });
  }

  /// 累积该 tab 的终端输出，最多每 200ms 或 8KB 触发一次上下文更新
  void _bufferChatOutput(String tabId, String data) {
    final buffer = _tabChatOutputBuffers.putIfAbsent(tabId, StringBuffer.new)
      ..write(data);
    if (buffer.length >= _chatOutputMaxChars) {
      _flushChatOutput(tabId);
      return;
    }
    _tabChatOutputTimers[tabId] ??= Timer(
      const Duration(milliseconds: _chatOutputFlushMs),
      () => _flushChatOutput(tabId),
    );
  }

  void _flushChatOutput(String tabId) {
    _tabChatOutputTimers.remove(tabId)?.cancel();
    final buffer = _tabChatOutputBuffers.remove(tabId);
    if (buffer == null || buffer.isEmpty) return;
    var text = buffer.toString();
    if (text.length > _chatOutputMaxChars) {
      text = text.substring(text.length - _chatOutputMaxChars);
    }
    if (!mounted) return;
    final hostId = _tabById(tabId)?.hostId;
    if (hostId == null) return;
    ref.read(chatProvider.notifier).updateLastOutput(text, hostId: hostId);
  }

  void _discardChatOutput(String tabId) {
    _tabChatOutputTimers.remove(tabId)?.cancel();
    _tabChatOutputBuffers.remove(tabId);
  }

  /// 统一切换到指定 tab：每 tab 的 Terminal/输出订阅已常驻，这里只切状态。
  void _switchToTab(tp.TerminalTab tab) {
    _currentTabId = tab.id;
    _initTabPanelState(tab);
    _ensureTabTerminal(tab);
    _chatControllerFor(tab.id);

    // 更新各 provider 的当前 tab（switchTab 已恢复该 tab 的 engine/ssh/model）
    _placeholderError = null; // 已有标签可承载提示，不再需要整屏占位
    ref.read(chatProvider.notifier).switchTab(tab.id, hostId: tab.hostId);
    ref.read(agentProvider.notifier).switchTab(tab.id, hostId: tab.hostId);
    // 不再调用 setSSHService — switchTab 已恢复该 tab 的 SSH 服务，
    // 避免每次切换都重新 collectSystemInfo

    setState(() {});

    // 首帧渲染后确保 PTY 尺寸与终端视图同步，修复 Tab 补全时 prompt 被覆盖的问题
    _scheduleSizeSync(tab);
  }

  /// 等一帧让 xterm 完成布局，之后 `viewWidth/viewHeight` 才是实测出来的可视区
  /// 尺寸。新建的 Terminal 固定从 80×24 起算，不布局就读不到真实列数。
  /// 超时只是退回 80×24（与加这段之前的行为一致），建连不能卡在这里 ——
  /// 息屏时 endOfFrame 可能迟迟不来，所以必须带超时。
  Future<void> _awaitViewportLayout(Terminal? term) async {
    if (term == null) return;
    await WidgetsBinding.instance.endOfFrame
        .timeout(const Duration(milliseconds: 300), onTimeout: () {});
  }

  /// 把 xterm 报来的尺寸合并一拍后再推给 PTY / SSH 通道。
  ///
  /// `Terminal.resize()` 在改尺寸前先无条件回调 onResize，而 `RenderTerminal`
  /// 每次布局都会按「当前可视行数」调它。键盘弹收动画每帧改一次高度，且每个 tab
  /// 的工作区都常驻（Offstage 只是不 paint，performLayout 照跑），于是一次动画 =
  /// 每个 tab 几十次 resizeTerminal / SIGWINCH；远端每次收到都会重绘整屏。
  /// 动画中途的那些尺寸没人关心，所以只保留窗口结束时的最后一帧。
  ///
  /// [send] 在窗口结束时才解析目标通道：重连会换 service 对象，捕获 tab 而不是
  /// tab.service 才能让重连后的尺寸落到新连接上。
  void _schedulePtyResize(
      String key, void Function(int w, int h) send, int w, int h) {
    if (_ptyResizeSent[key] == (w, h)) return;
    _ptyResizeTimers.remove(key)?.cancel();
    _ptyResizeTimers[key] = Timer(const Duration(milliseconds: 120), () {
      _ptyResizeTimers.remove(key);
      if (!mounted) return;
      _ptyResizeSent[key] = (w, h);
      send(w, h);
    });
  }

  /// tab / pane 销毁时丢掉它的合并状态，避免 map 只增不减（R8）
  void _forgetPtyResize(String key) {
    _ptyResizeTimers.remove(key)?.cancel();
    _ptyResizeSent.remove(key);
  }

  /// 延迟到 xterm 完成自身布局后，把终端视图尺寸推给 PTY/SSH 通道
  /// R2: 保留 Timer 引用，切换 tab / dispose 时取消，避免 Timer 在 widget 销毁后仍 pending
  void _scheduleSizeSync(tp.TerminalTab tab) {
    _lastResizeTab = tab;
    _resizeTimer?.cancel();
    _resizeTimer = Timer(const Duration(milliseconds: 150), () {
      if (!mounted) return;
      final currentTab = _lastResizeTab;
      if (currentTab == null) return;
      final term = _tabTerminals[currentTab.id];
      if (term == null) return;
      final termW = term.viewWidth;
      final termH = term.viewHeight;
      if (currentTab.isLocal) {
        currentTab.localService?.resize(termW, termH);
      } else {
        currentTab.service?.resize(termW, termH);
      }
    });
  }

  /// 在当前 tab 上重连（SSH 或本地终端）
  /// 保留 tabId、终端历史内容、订阅，仅替换底层 service
  Future<void> _reconnect() async {
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab == null) {
      // 没有活跃 tab，回退到首次连接流程
      if (widget.hostId == null) {
        _connectLocalTerminal();
      } else {
        _connectToHost();
      }
      return;
    }
    await _reconnectTab(tab);
  }

  /// 重连指定 tab（手动与空闲自动重连共用）。
  /// 调度、退避、executor 重绑由 notifier 承担；UI 副作用由
  /// reconnectedTabIds 事件统一触发，手动/自动两条路径完全一致。
  Future<void> _reconnectTab(tp.TerminalTab tab) async {
    if (tab.isConnecting) return;

    tp.TerminalTab? newTab;
    if (tab.isLocal) {
      // 重连会换一个全新 PTY，而 Terminal 是原来那个（保留回滚）。把它此刻实测的
      // 可视区尺寸传下去，新 shell 的第一条提示符才不会按 80 列打。
      final term = _tabTerminals[tab.id];
      newTab = await ref
          .read(tp.terminalProvider.notifier)
          .reconnectLocal(tab.id, columns: term?.viewWidth, rows: term?.viewHeight);
    } else {
      final host = ref.read(hostsProvider.notifier).getHostById(tab.hostId);
      if (host == null) {
        _showOperationMessage(L10n.str.terminalHostNotFound, isError: true);
        return;
      }
      final term = _tabTerminals[tab.id];
      newTab = await ref
          .read(tp.terminalProvider.notifier)
          .reconnect(tab.id, host,
              columns: term?.viewWidth, rows: term?.viewHeight);
    }
    if (!mounted) return;
    if (newTab == null) {
      // 失败原因存在 tab.connectionError 上，主区按状态渲染；这里补一条即时反馈
      _showOperationMessage(
          tab.connectionError ?? L10n.str.connectionFailedHint,
          isError: true);
    }
  }

  /// 重连成功后的 UI 副作用。业务层 executor 重绑已在 notifier 内完成，
  /// 因此页面销毁期间发生的重连同样完整生效。
  void _onReconnected(tp.TerminalTab tab) {
    // 终端的 onOutput 闭包读的是 tab 上的实时 service，重连不需要重绑订阅
    _ensureTabTerminal(tab);
    // 新会话的提示符与旧连接无关，旧连接的输出块与新 shell 也无关
    _tabCommandTrackers[tab.id]?.reset();
    _tabBlockTrackers[tab.id]?.reset();
    if (tab.id == _currentTabId) _scheduleSizeSync(tab);
  }

  void _showAddHostDialog() {
    // 弹出已保存服务器列表供选择（允许重复连接）
    final hosts = HostsDao.cached.toList();
    if (hosts.isEmpty) {
      context.push('/host/edit');
      return;
    }

    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    showModalBottomSheet(
      context: context,
      backgroundColor: tc.cardElevated,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(rLarge))),
      builder: (context) => SafeArea(
        top: false,
        child: Container(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Icon(Icons.add_circle_outline, size: 16, color: tc.brand),
                    const SizedBox(width: 8),
                    Text(l10n.terminalSelectServerForNewTab,
                        style: TextStyle(
                            color: tc.textMain,
                            fontSize: fBody,
                            fontWeight: FontWeight.w600)),
                    const Spacer(),
                    GestureDetector(
                      onTap: () {
                        Navigator.pop(context);
                        this.context.push('/host/edit');
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: tc.brand.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(rSmall),
                          border: Border.all(
                              color: tc.brand.withValues(alpha: 0.25)),
                        ),
                        child: Text(l10n.terminalCreateNew,
                            style: TextStyle(
                                fontSize: fMicro,
                                color: tc.brand,
                                fontWeight: FontWeight.w500)),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(color: tc.hairline, height: 1),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: hosts.length,
                  itemBuilder: (context, index) {
                    final host = hosts[index];
                    return ListTile(
                      dense: true,
                      leading: Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: host.tagColor != null
                              ? tagColors.firstWhere(
                                  (c) =>
                                      c.toARGB32().toString() == host.tagColor,
                                  orElse: () => tc.brand)
                              : tc.brand,
                          shape: BoxShape.circle,
                        ),
                      ),
                      title: Text(host.name,
                          style:
                              TextStyle(fontSize: fBody, color: tc.textMain)),
                      subtitle: Text('${host.username}@${host.host}',
                          style: TextStyle(
                              fontSize: fMicro,
                              color: tc.textSub,
                              fontFamily: kMonoFontFamily,
                              fontFamilyFallback: kMonoFontFallback)),
                      trailing: Icon(Icons.open_in_new,
                          size: 14, color: tc.textMuted),
                      onTap: () {
                        Navigator.pop(context);
                        _openHostTab(host);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 补一次键盘状态同步：State 可能在 IME 已经弹起时才创建（路由重建、标签
    // 恢复），而 didChangeMetrics 只在 metrics 再变化时才会来。放帧后写是为了
    // 不在 build 期间通知 ValueListenableBuilder（会触发 markNeedsBuild）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncKeyboardUp();
    });
    final localTitle = AppLocalizations.of(context)?.terminalLocalTab;
    if (localTitle != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ref.read(tp.terminalProvider.notifier).syncLocalTabTitle(localTitle);
        }
      });
    }
    final route = ModalRoute.of(context);
    if (route is PageRoute<dynamic> && route != _subscribedRoute) {
      if (_subscribedRoute != null) appRouteObserver.unsubscribe(this);
      _subscribedRoute = route;
      appRouteObserver.subscribe(this, route);
    }
  }

  /// 从设置页等子路由返回：设置页里的端点/模型改动不会自动进入已存在的
  /// Agent 引擎，这里强制重读端点并同步当前 host 的模型配置。
  @override
  void didPopNext() {
    _refreshModelsAfterSettings();
  }

  Future<void> _refreshModelsAfterSettings() async {
    if (!mounted) return;
    await ref.read(aiEndpointsProvider.notifier).loadEndpoints();
    if (!mounted) return;
    _syncModelWithEndpoints(ref.read(aiEndpointsProvider));
    setState(() {});
  }

  /// 从当前平台 inset 刷新「键盘是否顶起」。
  ///
  /// 平台 inset 是物理像素，这里只判 `> 0`，不做单位换算。
  void _syncKeyboardUp() {
    final up = View.of(context).viewInsets.bottom > 0;
    if (_keyboardUp.value != up) _keyboardUp.value = up;
  }

  /// 键盘顶起/收起：只更新快捷按键行的让位判定。
  @override
  void didChangeMetrics() {
    if (!mounted) return;
    _syncKeyboardUp();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _keyboardUp.dispose();
    appRouteObserver.unsubscribe(this);
    _resizeTimer?.cancel();
    _resizeTimer = null;
    for (final t in _ptyResizeTimers.values) {
      t.cancel();
    }
    _ptyResizeTimers.clear();
    _ptyResizeSent.clear();
    _chatScrollThrottle?.cancel();
    _chatScrollThrottle = null;
    for (final sub in _tabOutputSubscriptions.values) {
      sub.cancel();
    }
    _tabOutputSubscriptions.clear();
    for (final sub in _tabChatOutputSubscriptions.values) {
      sub.cancel();
    }
    _tabChatOutputSubscriptions.clear();
    for (final timer in _tabChatOutputTimers.values) {
      timer.cancel();
    }
    _tabChatOutputTimers.clear();
    _tabChatOutputBuffers.clear();
    for (final timer in _tabTermWriteTimers.values) {
      timer.cancel();
    }
    _tabTermWriteTimers.clear();
    _tabTermWriteBuffers.clear();
    for (final sub in _paneOutputSubscriptions.values) {
      sub.cancel();
    }
    _paneOutputSubscriptions.clear();
    for (final timer in _paneTermWriteTimers.values) {
      timer.cancel();
    }
    _paneTermWriteTimers.clear();
    _paneTermWriteBuffers.clear();
    // 额外 pane 是真实 PTY / SSH shell：页面销毁必须收干净，否则留下孤儿进程
    for (final session in _paneSessions.values) {
      session.close();
    }
    _paneSessions.clear();
    _paneOpening.clear();
    _tabPaneLayout.clear();
    _paneTerminals.clear();
    // 重连完成事件订阅：定时器已随 notifier 保活，这里只断开页面自己的监听
    _reconnectSub?.cancel();
    _reconnectSub = null;
    _lastTabStatus.clear();
    for (final recorder in _sessionRecorders.values) {
      recorder.close();
    }
    _sessionRecorders.clear();
    for (final service in _portForwardServices.values) {
      service.dispose();
    }
    _portForwardServices.clear();
    _scrollController.dispose();
    for (final controller in _chatScrollControllers.values) {
      controller.dispose();
    }
    _chatScrollControllers.clear();
    for (final notifier in _tabPanelDragWidth.values) {
      notifier.dispose();
    }
    _tabPanelDragWidth.clear();
    final notifier = _agentNotifier;
    if (notifier != null && notifier.secretRequestHandler == _requestSecret) {
      notifier.secretRequestHandler = null;
    }
    if (notifier != null &&
        notifier.localDirRequestHandler == _requestLocalDir) {
      notifier.localDirRequestHandler = null;
    }
    if (notifier != null &&
        notifier.interactiveInputRequestHandler == _requestInteractiveInput) {
      notifier.interactiveInputRequestHandler = null;
    }
    _agentNotifier = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 终端字号是终端自己的状态（Ctrl +/- 改它），顶栏外观浮层的字号控件走
    // settingsProvider。两边入口现在都统一写 settingsProvider，但终端本地
    // 字号仍需要跟随外部改动（例如设置页/迁移逻辑改了值），所以保留监听。
    ref.listen(settingsProvider.select((s) => s['terminalFontSize']),
        (_, next) {
      if (next is num && next.toDouble() != _terminalFontSize) {
        setState(() => _terminalFontSize = next.toDouble().clamp(8.0, 24.0));
      }
    });
    final host = widget.hostId != null
        ? ref.watch(hostsProvider.notifier).getHostById(widget.hostId!)
        : null;
    final terminalState = ref.watch(tp.terminalProvider);
    // chatProvider 只在这里贡献 error；不要 watch 整个状态，否则每个终端
    // 输出 chunk 都会让整页（终端 + 所有 tab + AI 面板）重建。
    final chatError = ref.watch(chatProvider.select((s) => s.error));
    // 只订阅低频字段：流式 chatItems/liveReasoning 每个 chunk 都在变，
    // 若全量 watch，整页（含所有 Offstage tab 工作区）每秒重建 10~15 次。
    // 高频部分由活动 tab 的 AI 面板 Consumer 局部订阅（见 _buildMainBody）。
    ref.watch(agentProvider.select((s) => (
          s.status,
          s.error,
          s.isCompacting,
          s.goal,
          s.permissionMode,
          s.isWebSearchEnabled,
          s.isOrchestratorMode,
          s.pendingConfirmCommand,
          s.pendingOptions,
          s.hostId,
          s.conversationId,
          s.summary,
          s.chatItems.length,
        )));
    final agentState = ref.read(agentProvider);
    final activeTab = terminalState.activeTab;

    final tc = ThemeColors.of(context);

    // 手机端：根据屏幕方向自动设置 AI 面板位置
    _updateMobilePositionForActive();

    // ref.listen 必须在 build 中无条件调用，否则面板收起时 listener 消失会触发 assertion
    // 只跟随聊天内容长度/流式文本变化滚动；终端输出更新 lastCommandOutput 时不再打断滚动
    ref.listen<(String?, int)>(
      chatProvider
          .select((s) => (s.currentAssistantMessage, s.messages.length)),
      (_, __) => _scrollChatToBottom(),
    );
    ref.listen(agentProvider, (_, state) {
      if (state.chatItems.isNotEmpty) {
        _scrollChatToBottom();
      }
    });
    // 设置页改了端点/模型后同步当前 host；运行中延后到任务结束，
    // 避免保存配置顺手把正在跑的任务取消掉。
    ref.listen<List<AIEndpoint>>(aiEndpointsProvider, (_, __) {
      _scheduleModelSync();
    });
    ref.listen<AgentState>(agentProvider, (prev, next) {
      // paused / waitingConfirm 也算“任务未结束”。只比较 isRunning 会把
      // 暂停当成结束，在任务仍持有引擎时同步模型并把它取消。
      if (_pendingModelSync &&
          _agentStateBusy(prev) &&
          !_agentStateBusy(next)) {
        _scheduleModelSync();
      }
    });
    // tab 对象在 provider 里原地复用，prev/next state 拿到的是同一实例，
    // 无法靠比较 prev/next 得到状态迁移，用 _lastTabStatus 自己记上一帧的值。
    ref.listen<tp.TerminalState>(tp.terminalProvider, (prev, next) {
      for (final tab in next.tabs) {
        final oldStatus = _lastTabStatus[tab.id];
        _lastTabStatus[tab.id] = tab.status;
        if (!tab.isLocal &&
            oldStatus != tp.TabStatus.connected &&
            tab.status == tp.TabStatus.connected) {
          // 重连成功：掉线时作废的额外 pane 补开回来（用户重连的意图就是
          // 「继续用这一套终端」，不该还要他逐屏点一次）
          _reopenPaneSessions(tab);
        }
        if (!tab.isLocal &&
            oldStatus == tp.TabStatus.connected &&
            tab.status == tp.TabStatus.lost) {
          // 额外 pane 的 shell 挂在同一个 client 上，掉线即作废（先清后重连，
          // 否则重连补开了新 client，旧 pane 还握着已关闭的会话）
          _invalidatePaneSessions(tab.id);
          // 自动重连已由 TerminalNotifier 在 onDisconnected 里调度，
          // 不再依赖本页面的生命周期。
        }
      }
      // 先建 id Set，避免对每个 map entry 线性扫描 tabs（O(n²)→O(n)）
      final tabIds = next.tabs.map((t) => t.id).toSet();
      _lastTabStatus.removeWhere((id, _) => !tabIds.contains(id));
      // 兜底：标签在别处被关掉时，额外 pane 的会话也要跟着收
      _tabPaneLayout.removeWhere((id, layout) {
        if (tabIds.contains(id)) return false;
        for (final paneId in layout.paneIds) {
          if (paneId != id) _disposePane(paneId);
        }
        return true;
      });
    });

    return Scaffold(
      backgroundColor: tc.bg,
      resizeToAvoidBottomInset: true,
      // Ctrl+K / ⌘K 命令面板：挂在页面级 Shortcuts 上，终端焦点节点未消费的
      // 按键会冒泡到这里（keymap 默认可重绑表里没有 K，不抢 shell 的键）。
      body: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyK, control: true):
              _showCommandPalette,
          const SingleActivator(LogicalKeyboardKey.keyK, meta: true):
              _showCommandPalette,
        },
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          // v4 §3.4：窗口主体底叠 48px 更淡网格（tc.grid 50%）；只在大面积底上，
          // 不进入卡片/终端/面板内部。
          child: GridBackground(
            major: true,
            child: Column(
              // 顶栏必须横贯全宽（默认 center 会让无 width 的子项收缩居中）。
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 顶部栏（标签 + 工具）
                _buildTopBar(host, terminalState, activeTab),

                // 每个 tab 一棵常驻工作区；切换只改 Offstage，不销毁/重建
                Expanded(
                  child: _buildTabWorkspaces(
                      chatError, agentState, terminalState, activeTab),
                ),

                // 窗口底读数条已按用户要求移除（连接状态 / 终端尺寸 / 模型 / tokens
                // 一行占 24dp 纯属多余）：Agent 进度与 tokens 由输入框下的
                // AgentMetricsBar 承担，模型在面板头与输入框底部 chip 里，连接状态
                // 在标签圆点上。Column 最后一段回到移动端快捷按键行。

                // 快捷按键行（仅 Android / iOS 显示，桌面端不需要）
                //
                // 键盘顶起时隐藏这一行腾出空间 —— 但只对「Agent 输入框」生效：
                // 终端里这排 Esc/Ctrl/方向键是手指唯一能用的修饰键，终端键盘弹出时
                // 必须留在键盘上方（Scaffold 会按 IME 高度收缩 body，这行自然贴到
                // 键盘上沿）；Agent 输入时它只会挤占消息区，让 IME 直接顶掉更舒服。
                //
                // 判据必须带上键盘状态：只用输入框焦点会把「按返回键收起键盘但输入框
                // 仍持有焦点」也算成隐藏，此时键盘已不在，而这行是 Column 最后一段、
                // 负责顶开底部 inset —— 一隐藏，那 90px 就空出来，底栏内容被手势导航
                // 条压住（真机实测）。
                //
                // 键盘状态来自 `_keyboardUp`（didChangeMetrics + View.of），不能用
                // MediaQuery.viewInsetsOf：本页开了 resizeToAvoidBottomInset，Scaffold
                // 会把 body 这层 MediaQuery 的 bottom inset 摘掉（scaffold.dart 的
                // `removeBottomInset: _resizeToAvoidBottomInset`），body 里读到的
                // viewInsets.bottom 恒为 0 —— 之前那条 `> 0` 判定永远不成立，这行
                // 于是从来没被隐藏过。只在 notifier 变化时重建这一棵子树，页面不会
                // 跟着 IME 动画每帧重建。
                if (_isMobile)
                  ValueListenableBuilder<bool>(
                    valueListenable: _keyboardUp,
                    builder: (context, keyboardUp, __) {
                      if (_aiInputFocused && keyboardUp) {
                        return const SizedBox.shrink();
                      }
                      return _buildQuickKeysBar(activeTab);
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 每个 tab 一棵常驻工作区。
  ///
  /// 用 Offstage 而不是只渲染 active tab：终端滚动、Agent 消息的展开状态、
  /// 监控历史都由各自的 widget/服务持有，切 tab 不能被重建。非活跃 tab
  /// 停止动画并排除焦点，但输出/采样继续写自己的缓冲。
  Widget _buildTabWorkspaces(
    String? chatError,
    AgentState activeAgentState,
    tp.TerminalState terminalState,
    tp.TerminalTab? activeTab,
  ) {
    final tabs = terminalState.tabs;
    if (tabs.isEmpty) {
      return _buildMainBody(chatError, activeAgentState, null, isActive: true);
    }
    final notifier = ref.read(agentProvider.notifier);
    final activeId = activeTab?.id;
    for (final tab in tabs) {
      // 兜底：从 provider 恢复出来的历史 tab 可能还没在页面里建过 Terminal/布局快照
      _initTabPanelState(tab);
      _ensureTabTerminal(tab);
    }
    if (activeTab != null) {
      _terminal = _tabTerminals[activeTab.id] ?? _terminal;
    }
    _clearSftpOnLocalTab();
    return Stack(
      fit: StackFit.expand,
      children: [
        for (final tab in tabs)
          Offstage(
            offstage: tab.id != activeId,
            child: ExcludeFocus(
              excluding: tab.id != activeId,
              child: TickerMode(
                enabled: tab.id == activeId,
                child: KeyedSubtree(
                  key: ValueKey('tab-workspace-${tab.id}'),
                  child: _buildMainBody(
                    chatError,
                    tab.id == activeId
                        ? activeAgentState
                        : notifier.stateForScope(tab.id, hostId: tab.hostId),
                    tab,
                    isActive: tab.id == activeId,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 主体区域：终端 + AI 面板 + SFTP 侧面板，根据面板位置切换布局
  Widget _buildMainBody(
      String? chatError, AgentState agentState, tp.TerminalTab? tab,
      {required bool isActive}) {
    // 终端视图。主区渲染只看活动标签自己的连接阶段：页面级不再留一份
    // "连接中"副本，否则顶栏指向新标签、画面还停在旧标签。
    final placeholder = _buildConnectionPlaceholder(tab);

    final terminalView = Stack(
      children: [
        // 分屏时这里是一整块平铺区（每屏一条会话）；未分屏就是单屏。
        // tab == null（还没有任何标签）时保留一份裸终端，只为让过渡态有底色。
        tab == null
            ? term_widget.TerminalView(
                terminal: _terminal,
                fontSize: _terminalFontSize,
                paletteId: ref.watch(settingsProvider
                    .select((s) => s['terminalPalette'] as String?)),
                keymap: TerminalKeymap.fromSettings(ref.watch(
                    settingsProvider.select((s) => s['terminalKeybindings']))),
                active: isActive,
                isLocal: true,
                copyOnSelect: ref.watch(settingsProvider
                    .select((s) => s['terminalCopyOnSelect'] != false)),
                onCommandPalette: _showCommandPalette,
              )
            : _buildTerminalArea(tab, isActive: isActive),
        // AnimatedSwitcher 常驻：让它从"过渡/错误视图"切回空占位，
        // 连接成功时才有淡出动画（整个开关被移除的话是直接消失）
        Positioned.fill(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            child: placeholder ?? const SizedBox.shrink(),
          ),
        ),
        if (tab != null &&
            (tab.status == tp.TabStatus.reconnecting ||
                tab.status == tp.TabStatus.lost))
          Positioned(
            top: 8,
            right: 8,
            child: _buildDisconnectedChip(tab),
          ),
      ],
    );

    // 监控面板包装：在终端下方插入监控横幅（仅在已连接且该 host 开关开启时）
    final monitorService = _getOrCreateMonitorService(tab);
    final showMonitor = tab != null &&
        !_isFocusModeFor(tab.id) &&
        _monitorVisibleFor(tab) &&
        monitorService != null;
    final terminalArea = showMonitor
        ? Column(
            children: [
              Expanded(child: terminalView),
              // 手机端顶栏撤了监控开关，横幅自己是唯一的收起入口（桌面端不传）
              ServerMonitorPanel(
                service: monitorService,
                onHide: _isMobile ? () => _toggleMonitorVisible(tab) : null,
              ),
            ],
          )
        : terminalView;

    // SFTP 与 AI 正交：AI 占右列 → SFTP 挂终端列下方；AI 在底/收起 →
    // SFTP 挂右侧列。挂载点必须在选择 AI 方位的分支**内侧**，否则底部态的
    // SFTP 会横铺整屏、把 AI 一起顶上去。
    final showSftp = _sftpVisibleFor(tab);

    // P0-1: AI 面板支持完全收起
    Widget mainContent;
    if (!_effectiveAiVisible(tab?.id)) {
      // AI 面板收起状态：终端占满全屏。
      // 早先这里包了一层「上滑展开 AI」的 GestureDetector，但终端本身就要靠
      // 单指纵向拖动来滚动回滚区 / 给全屏程序发方向键，两者必然抢手势；而且
      // 顶栏右侧已经有明确的 AI 开关按钮。终端操作优先，不再用滑动换面板。
      mainContent = showSftp && tab != null
          ? _withSftpRight(terminalArea, tab, active: isActive)
          : terminalArea;
    } else {
      // AI 面板展开状态：保持现有分栏布局
      mainContent = LayoutBuilder(builder: (context, constraints) {
        final totalW = constraints.maxWidth;
        final totalH = constraints.maxHeight;
        final position = _aiPanelPositionFor(tab?.id);
        // 设计稿「窄窗口自动上下堆叠」：窗口放不下「80 列终端 + 240px 面板」时，
        // 右侧分栏自动退回底部，否则终端会被硬挤到 80 列以下（vim/htop 先坏）。
        // 只影响本次渲染，不改用户存下来的方位偏好。
        //
        // 例外：移动设备横屏 —— 手机已锁竖屏，这里只有平板会命中。平板的宽度本来
        // 就只有 ~900dp，按 80 列 + 240 面板算永远「太窄」→ 右栏永远退回底部，
        // 用户看到的「横屏 AI 在右边」等于没实现。横屏是平板并排看终端+AI 的主
        // 场景，放宽到约 50 列（vim 仍可用）即可：面板右置优先，终端按实际宽度
        // 自适应列数。
        final isTabletLandscape = _isMobile &&
            MediaQuery.orientationOf(context) == Orientation.landscape;
        final minTerminalW = isTabletLandscape
            ? minTerminalWidthForFontSize(_terminalFontSize) * 0.62
            : minTerminalWidthForFontSize(_terminalFontSize);
        final tooNarrowForRight = totalW < minTerminalW + 240 + 20;
        final isRight =
            position == _AiPanelPosition.right && !tooNarrowForRight;
        // 非底部态的 SFTP（右列）挂在分栏结果外侧。
        Widget sftpCol(Widget content) => showSftp && tab != null
            ? _withSftpRight(content, tab, active: isActive)
            : content;

        // 拖拽只写这条 notifier，不走整页 setState。
        final panelDrag = _panelDragNotifierFor(tab?.id);
        final panelExtent = isRight ? totalW : totalH;

        void onDrag(DragUpdateDetails details) {
          // 直接记像素宽度：拖到哪就是哪，不再折成比例 —— 比例会随窗口大小
          // 漂移，而设计稿这一列是固定宽度。
          final current =
              panelDrag.value ?? _aiPanelWidthFor(tab?.id) ?? _kAiPanelDefaultWidth;
          // 右列：向左拖 = 面板变宽；底部：向上拖 = 面板变高。
          final delta = isRight ? -details.delta.dx : -details.delta.dy;
          panelDrag.value = (current + delta)
              .clamp(240.0, panelExtent * _maxPanelRatio)
              .toDouble();
        }

        // 拖拽结束才把像素宽度写回 map / 存盘：拖动过程中布局只认 notifier，
        // 避免每帧都走一遍「写状态 → 整页重建」。
        void onDragEnd() {
          final px = panelDrag.value;
          if (px == null) return;
          // 交回 map：方向/容器尺寸变化后仍按比例换算，不沿用旧像素
          panelDrag.value = null;
          // 标签已经关掉（另一根手指点了关闭）：手势的收尾晚于标签销毁，
          // 别再往已经删掉的 tab 上写宽度、也别落盘。
          if (tab != null && _tabById(tab.id) == null) return;
          if (tab != null) _tabAiPanelWidth[tab.id] = px;
          _defaultAiPanelWidth = px;
          _savePanelLayout(savePosition: false);
        }

        final tc = ThemeColors.of(context);
        // 移动端右栏布局没有手柄（手机只有底部布局），底部布局则给一条手指可抓的横杠。
        final dragHandle = _isMobile
            ? (isRight
                ? const SizedBox.shrink()
                : GestureDetector(
                    // 移动端底部布局：可拖拽调整高度的手柄
                    behavior: HitTestBehavior.opaque,
                    onPanUpdate: onDrag,
                    onPanEnd: (_) => onDragEnd(),
                    onPanCancel: onDragEnd,
                    child: Container(
                      // 手指按不准 20×4：热区给到 28 高，横杠加长到 80×6。
                      // 再高就要从已经很紧的 AI 面板里抢高度了。
                      height: 28,
                      width: double.infinity,
                      color: Colors.transparent,
                      child: Center(
                        child: Container(
                          width: 80,
                          height: 6,
                          decoration: BoxDecoration(
                            color: tc.textMuted.withValues(alpha: 0.6),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),
                    ),
                  ))
            : GestureDetector(
                onPanUpdate: onDrag,
                onPanEnd: (_) => onDragEnd(),
                onPanCancel: onDragEnd,
                child: MouseRegion(
                  cursor: isRight
                      ? SystemMouseCursors.resizeColumn
                      : SystemMouseCursors.resizeRow,
                  child: _panelDivider(vertical: isRight, tc: tc),
                ),
              );

        // 活动 tab 的 AI 面板局部订阅完整 agent 状态：流式高频更新只重建
        // 这棵子树，不再带动整页和其他 tab 工作区。非活动 tab 用页面传入的
        // 快照（Offstage 不可见，切回时页面重建会刷新）。
        final aiContent = isActive
            ? Consumer(builder: (_, ref, __) {
                final liveState = ref.watch(agentProvider);
                return Column(
                  children: [
                    Expanded(child: _buildAIPanel(chatError, liveState, tab)),
                    _buildBottomBar(liveState, tab),
                  ],
                );
              })
            : Column(
                children: [
                  Expanded(child: _buildAIPanel(chatError, agentState, tab)),
                  _buildBottomBar(agentState, tab),
                ],
              );

        // AI 占右列时，SFTP 只能挂在终端列的下方（设计稿 "center ai"/"sftp ai"）。
        final rightTerminalColumn = isRight && showSftp && tab != null
            ? _withSftpBottom(terminalArea, tab, active: isActive)
            : terminalArea;

        // 拖拽期间只重建「分栏 + 手柄」这棵子树：terminalArea / aiContent 传的
        // 是同一个 widget 实例，Flutter 在 updateChild 里短路，终端 widget 树和
        // Agent 消息列表不会跟着重建（这是手机上拖动掉帧的主因）。
        final split = ValueListenableBuilder<double?>(
          valueListenable: panelDrag,
          builder: (context, draggedWidth, __) {
            // 80 列保护：横向分栏时终端一侧不得被面板挤到 80 列以下。
            // 像素宽度 → 本次容器的比例。横向默认 436（设计稿 v4 `.ai{width:436px}`
            // 的固定列宽），拖过分隔条就用手动值；240px 下限同样换算成比例交给
            // 同一条 clamp。底部堆叠（窄窗口/手机竖屏）沿用旧高度 320px：
            // 436 是「列宽」不是「行高」，直接当高度会在 360×640 竖屏 overflow。
            final wantWidth = draggedWidth ??
                _aiPanelWidthFor(tab?.id) ??
                (isRight
                    ? _kAiPanelDefaultWidth
                    : _kAiPanelBottomDefaultHeight);
            final ratio = panelExtent > 0
                ? (wantWidth / panelExtent).clamp(0.0, 1.0)
                : 0.25;
            final minRatio = panelExtent > 0
                ? (240.0 / panelExtent).clamp(0.0, 1.0)
                : _minPanelRatio;
            final aiPanelSize = aiPanelSizeFor(
              totalExtent: panelExtent,
              ratio: ratio,
              enforce80Cols: isRight,
              fontSize: _terminalFontSize,
              minRatio: minRatio,
              maxRatio: _maxPanelRatio,
            );

            if (isRight) {
              return Row(
                children: [
                  Expanded(child: rightTerminalColumn),
                  dragHandle,
                  SizedBox(width: aiPanelSize, child: aiContent),
                ],
              );
            }
            // 底部布局：移动端 AI 面板顶部添加下滑收起手势
            final aiPanelWithSwipe = _isMobile
                ? GestureDetector(
                    onVerticalDragEnd: (details) {
                      // 下滑速度超过阈值时收起 AI 面板
                      if (details.primaryVelocity != null &&
                          details.primaryVelocity! > 300) {
                        setState(() => _setAiPanelVisible(tab?.id, false));
                      }
                    },
                    child: SizedBox(height: aiPanelSize, child: aiContent),
                  )
                : SizedBox(height: aiPanelSize, child: aiContent);

            return Column(
              children: [
                Expanded(child: terminalArea),
                dragHandle,
                aiPanelWithSwipe,
              ],
            );
          },
        );

        // 底部布局的 SFTP 挂在分栏外侧，包在 notifier 外面 —— 它不随拖拽变化，
        // 不该跟着每帧重建。
        return isRight ? split : sftpCol(split);
      });
    }

    return mainContent;
  }

  /// 某个 tab 的内嵌 SFTP 面板。
  ///
  /// 保活由各 tab 工作区外层的 Offstage 负责（切 tab 只隐藏不销毁），
  /// 所以这里不再需要多 tab 共享一个 Stack。key 带上初始目录，
  /// 「在 SFTP 中定位」换目录时让面板按新目录重新加载。
  Widget _buildTabSftpPanel(tp.TerminalTab tab, {required bool active}) {
    return SftpPanel(
      key: ValueKey(
          'sftp-${tab.id}-${tab.hostId}-${_tabSftpInitialPath[tab.id] ?? ''}'),
      hostId: tab.hostId,
      embedded: true,
      dropEnabled: active,
      initialPath: _tabSftpInitialPath[tab.id],
      onClose: () => setState(() {
        _tabSftpVisible[tab.id] = false;
        // 关闭后清掉定位目标，下次从默认目录打开
        _tabSftpInitialPath.remove(tab.id);
      }),
    );
  }

  /// SFTP 是否应该显示在该 tab 上（专注模式只压制显示，状态与高度保留）。
  bool _sftpVisibleFor(tp.TerminalTab? tab) =>
      tab != null &&
      !_isMobile &&
      !tab.isLocal &&
      (_tabSftpVisible[tab.id] ?? false) &&
      !_isFocusModeFor(tab.id);

  /// 「终端列 + 底部 SFTP」—— 设计稿 `.shell.sftp-on.sftp-bottom` 的
  /// `"center ai" / "sftp ai"`：SFTP 只吃终端列的下方，AI 保持通高右列。
  /// 包在「终端+AI」外层会横铺整屏把 AI 顶上去，那是错的挂载点。
  Widget _withSftpBottom(Widget terminalColumn, tp.TerminalTab tab,
      {required bool active}) {
    final tc = ThemeColors.of(context);
    return Column(
      children: [
        Expanded(child: terminalColumn),
        // SFTP 拖拽调整高度手柄
        GestureDetector(
          onPanUpdate: (details) {
            setState(() {
              _sftpPanelHeight -= details.delta.dy;
              _sftpPanelHeight = _sftpPanelHeight
                  .clamp(_minSftpHeight, _maxSftpHeight)
                  .toDouble();
            });
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeRow,
            child: _panelDivider(vertical: false, tc: tc),
          ),
        ),
        SizedBox(
            height: _sftpPanelHeight,
            child: _buildTabSftpPanel(tab, active: active)),
      ],
    );
  }

  /// 终端与面板（AI / SFTP）之间的分隔线。
  ///
  /// 设计稿只有一条 1px 发丝线（tc.border）。「能拖的热区」与「看得见的线」
  /// 必须分开：热区留 5px（太窄拖不住），可见部分收成 1px。以前 SFTP
  /// 把整条 4px 都填成 60% 灰，在两块深色面板之间像一道亮缝 —— 现在 AI 与
  /// SFTP 共用这一份，视觉真正同源，不会再一边细线一边灰条。
  ///
  /// 线贴在面板一侧（竖线靠右、横线靠下），不再居中：居中时热区里线到面板
  /// 之间还剩 2dp 死边，底坞左内边距 14 会看成 16，比右侧 14 宽出一截。
  Widget _panelDivider({required bool vertical, required ThemeColors tc}) {
    return SizedBox(
      width: vertical ? 5 : double.infinity,
      height: vertical ? double.infinity : 5,
      child: Align(
        alignment: vertical ? Alignment.centerRight : Alignment.bottomCenter,
        child: Container(
          width: vertical ? 1 : double.infinity,
          height: vertical ? double.infinity : 1,
          color: tc.border,
        ),
      ),
    );
  }

  /// 「内容 + 右列 SFTP」—— AI 在底/收起时 SFTP 走右侧列，
  /// 与 AI 永远不在同一根轴上抢空间。
  Widget _withSftpRight(Widget content, tp.TerminalTab tab,
      {required bool active}) {
    final tc = ThemeColors.of(context);
    return Row(
      children: [
        Expanded(child: content),
        // SFTP 拖拽调整宽度手柄
        GestureDetector(
          onPanUpdate: (details) {
            setState(() {
              _sftpPanelWidth -= details.delta.dx;
              _sftpPanelWidth =
                  _sftpPanelWidth.clamp(_minSftpWidth, _maxSftpWidth);
            });
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeColumn,
            child: _panelDivider(vertical: true, tc: tc),
          ),
        ),
        SizedBox(
            width: _sftpPanelWidth,
            child: _buildTabSftpPanel(tab, active: active)),
      ],
    );
  }

  /// 切到本地终端时清掉该 tab 的 SFTP 面板（本地没有远端文件系统可看）。
  void _clearSftpOnLocalTab() {
    if (_isMobile) return;
    final currentTabId = ref.read(tp.terminalProvider).activeTabId;
    if (currentTabId == null) return;
    final activeTab = ref.read(tp.terminalProvider).activeTab;
    if (activeTab == null ||
        !activeTab.isLocal ||
        !(_tabSftpVisible[currentTabId] ?? false)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _tabSftpVisible[currentTabId] = false);
    });
  }

  // ==================== 顶部栏 ====================
  /// 三段式结构：标签区（+ 号紧贴标签）/ 弹性空白 / 右侧操作区
  Widget _buildTopBar(
      dynamic host, tp.TerminalState terminalState, tp.TerminalTab? activeTab) {
    final tc = ThemeColors.of(context);
    // 移动端整窗从 y=0 起绘制，状态栏 inset 必须由这条栏自己避让，
    // 否则标签与右侧动作组会画在状态栏底下（真机实测 padding.top=32.7dp）。
    final topInset = MediaQuery.paddingOf(context).top;
    return Container(
      // v4 .tbar：42px 高 canvas 底 + 下边线 line；标签满高铺到顶栏上下沿，
      // 选中态底部的 2px run 指示条因此贴在下边线上（§5 WP1）。
      height: _kTopBarHeight + topInset,
      // 右侧动作组收 4：最后一个 ⋯ 图标 16px 居中在 32 命中区里，可见墨迹的
      // 右缘约 4 + 8 + 2.5 = 14.5dp，恰好与左侧首个标签内容（2 + 12 = 14dp）
      // 落在同一内容列，两侧留白对称。动作组内 32 命中区不能缩，所以不能把
      // padding 设成 14（那会把可见右缘推到 24dp 外）。
      // 手机端命中区放大到 40（kTopActMobileExtent）后，同样的 4 会把 ⋯ 可见
      // 右缘推到 4 + 12 + 2.5 = 18.5dp（真机实测 18.2dp，左列 14.9dp）；命中区
      // 不能缩、只能把整组贴到屏边：0 + 12 + 2.5 = 14.5dp，与桌面同列。
      padding: EdgeInsets.fromLTRB(0, topInset, _isMobile ? 0 : 4, 0),
      decoration: BoxDecoration(
        color: tc.bg,
        border: Border(bottom: BorderSide(color: tc.border, width: 1)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 左上角不放 LOGO + 应用名（用户明确要求去掉：与标签并排纯属多余，
          // 窗口标题栏已写着应用名）。标签区直接从顶栏左端开始。
          //
          // 标签区 + 末尾 "+"，整段 Expanded 吃掉左侧全部剩余宽度。
          //
          // 之前是 Flexible(ListView) 与 Spacer 两个弹性兄弟：RenderFlex 把
          // 剩余宽度对半分，标签条实际只画 70px 却占掉一半且不回收，右侧动作
          // 组因此停在窗口 70% 处（1267 宽的窗口实测停在 x=898）。窗口越宽，
          // 动作组离右边缘越远。改成单个 Expanded 后空白全部落在标签右侧，
          // "+" 仍是列表最后一项（紧贴最后一个标签），动作组贴住右边缘。
          Expanded(
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              // v4 .tbar：无品牌区后首个标签的内容（圆点/标题）要与下方终端文字、
              // AI 面板、输入区落在同一条 14dp 内容列上。标签自身还有 margin 2 +
              // 内边距 12，所以列表左内边距只补 0（2+12=14）。
              padding: EdgeInsets.zero,
              itemCount: terminalState.tabs.length + 1,
              itemBuilder: (context, index) {
                if (index == terminalState.tabs.length) {
                  return Align(
                    alignment: Alignment.centerLeft,
                    heightFactor: 1.0,
                    child: _buildAddTabButton(),
                  );
                }
                final tab = terminalState.tabs[index];
                final isActive = tab.id == terminalState.activeTabId;
                return Align(
                  alignment: Alignment.centerLeft,
                  heightFactor: 1.0,
                  child: _buildTabItem(tab, isActive, terminalState),
                );
              },
            ),
          ),
          // 命令面板入口（零占位导航的常驻把手）
          //
          // 手机端挪进 ⋯：这一格 + 外观/SFTP/监控 四个开关合计约 212px（77dp），
          // 直接挤掉标签区宽度。手机上四个都是低频动作，且各自都有兜底入口 ——
          // 见 [_buildGridMenuButton] 的「视图」组。AI 开关留下：它是唯一一个
          // 既要点开又要收回、且没有别的常驻入口的开关。
          if (!_isMobile) ...[
            _buildCommandPaletteButton(),
            const SizedBox(width: 4),
          ],
          // 右侧操作区：设计稿这里只有 5 个 32px 图标（菜单 / AI / SFTP / 监控），
          // 之前还塞了专注模式与字号，8 个图标连成一排占掉顶栏 37% 的宽度，
          // 视觉上比标签区还抢眼。专注模式在网格菜单里已有入口，字号归到
          // 顶栏外观浮层，这里只留全局开关。
          _buildTopBarActions(),
        ],
      ),
    );
  }

  /// 命令面板按钮（Ctrl+K 的可视化入口）
  ///
  /// v4 `.tbtn`：无边框透明底 + `·i` 15px 图标 + 裸键位文字（`.kbd` 无框、
  /// 9.5px、字距 .04em）。原先是带 1px 描边的盒子 + 深色键帽，顶栏上多出
  /// 一块「按钮」的重量，和方案页里轻量的一枚检索动作不一样。
  Widget _buildCommandPaletteButton() {
    final tc = ThemeColors.of(context);
    return Tooltip(
      message: UiText.t('命令面板 (Ctrl+K)', 'Command palette (Ctrl+K)'),
      waitDuration: const Duration(milliseconds: 500),
      child: _clickable(
        onTap: _showCommandPalette,
        borderRadius: BorderRadius.circular(rXSmall),
        child: Container(
          height: 26,
          constraints: const BoxConstraints(minWidth: 26),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.search_rounded, size: 15, color: tc.textSub),
              if (MediaQuery.sizeOf(context).width > 720) ...[
                const SizedBox(width: 5),
                Text('Ctrl K',
                    style: TextStyle(
                        fontSize: 9.5,
                        letterSpacing: 9.5 * 0.04,
                        color: tc.textMuted,
                        fontFamily: kMonoFontFamily,
                        fontFamilyFallback: kMonoFontFallback)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 右侧常驻动作区。
  ///
  /// 分成三层，顺序就是「碰到的频率」：
  /// 1. **外观**（主题 / 配色 / 字号）—— 用户要挨个切过去看效果的，必须一次点击到，
  ///    并且浮层里带一块按当前配色渲染的终端预览。以前它埋在「更多 → 终端字号
  ///    ／配色 → 另一个页面」三层里，只给八个配色名字，没人能靠想象选色。
  /// 2. **AI / SFTP / 监控** —— 面板开关，点一下布局就变。
  /// 3. **菜单** —— 去处置信和会话级操作，贴最右（平台惯例：溢出项在最外侧）。
  ///
  /// 以前这里是两个平级菜单（四宫格「功能菜单」+ ⋯「更多」），SFTP 和监控在两个
  /// 菜单里各有一份，设置也有两个入口 —— 用户不知道点哪个、也不知道点了会有什么
  /// 区别。现在只剩一个菜单，而且菜单里**不再出现顶栏已有的开关**。
  ///
  /// 手机端只留 AI + 菜单：屏幕 393dp，顶栏还要放会话标签。外观/SFTP/监控 挪进
  /// ⋯ 的「视图」「本终端」组（见 [_buildGridMenuButton]），那边不再受「不与顶栏
  /// 重复」约束 —— 顶栏这里本来就没有它们了。
  Widget _buildTopBarActions() {
    // 手机竖屏顶栏横向空间紧张，外观/SFTP/监控折进 ⋯ 菜单（v1.5.5 的空间回收）。
    // 手机锁竖屏后这条恒真；保留判断是为了平板横屏 —— 那里宽度足够，把三个入口
    // 直接放回来，横屏本来就是多面板并排的使用场景。
    final compact =
        _isMobile && MediaQuery.orientationOf(context) != Orientation.landscape;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // v4 `.tbar-acts{gap:2px}`：动作之间只留 2px，不再各隔 4px。
        if (!compact) ...[
          _buildAppearanceButton(),
          const SizedBox(width: 2),
        ],
        _buildAIPanelToggleButton(),
        if (!compact) ...[
          const SizedBox(width: 2),
          // SFTP 常驻开关
          _buildSftpToggleButton(),
          const SizedBox(width: 2),
          _buildMonitorToggleButton(),
        ],
        const SizedBox(width: 2),
        _buildGridMenuButton(),
      ],
    );
  }

  /// 顶栏「外观」：主题 + 配色 + 字号就地改，浮层里带实时预览。
  Widget _buildAppearanceButton() {
    final tc = ThemeColors.of(context);
    return MenuAnchor(
      controller: _appearanceMenu,
      // 按钮贴着右边缘，菜单要往左展开，否则会顶出窗口
      style: MenuStyle(
        alignment: AlignmentDirectional.bottomEnd,
        // v4 浮层材质（与 Popover / 右键菜单同一套）：s3 底 rFloat
        // line-strong + shadowFloat，elevation 由阴影承担，去掉 Material 12。
        backgroundColor: WidgetStatePropertyAll(tc.cardElevated),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        elevation: const WidgetStatePropertyAll(0),
        shadowColor: const WidgetStatePropertyAll(Colors.transparent),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rFloat),
            side: BorderSide(color: tc.borderStrong),
          ),
        ),
      ),
      alignmentOffset: const Offset(0, 6),
      menuChildren: [
        TerminalAppearancePanel(
          onMore: () {
            _appearanceMenu.close();
            // 进设置抽屉的「终端」组（回滚缓冲 / 会话日志 / 快捷键），
            // 就地改 —— 不跳整页。
            _showNavDrawer(NavDrawer.sectionSettings, group: 'terminal');
          },
        ),
      ],
      builder: (context, controller, child) => _buildTopAct(
        icon: Icons.palette_outlined,
        tooltip: UiText.t('终端配色与字号', 'Terminal colors & font size'),
        active: controller.isOpen,
        onTap: () => controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }

  /// 手机端的外观入口：⋯ 是 PopupMenu，装不下带预览的子面板，
  /// 所以整块 [TerminalAppearancePanel] 走底部弹层，实时预览原样保留。
  void _showAppearanceSheet() {
    final tc = ThemeColors.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: tc.cardElevated,
      // 默认弹层最高只有屏幕 9/16，比内容矮时里面的 SingleChildScrollView 也出不去
      // （它拿到的就是这块被截断的高度），「字号」和「终端设置」会被挤到视口外且滚不到。
      // 放开高度上限，弹层按内容长，装不下时才由滚动视图接手。
      isScrollControlled: true,
      // 撑满屏时也避开状态栏 / 刘海（仅 top/left/right，底部由内部 SafeArea 管）
      useSafeArea: true,
      // v4 浮层方角 rFloat（原 14 是胶囊化遗留）；底 sheet 只收上沿圆角。
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(
            top: Radius.circular(rFloat)),
        side: BorderSide(color: tc.borderStrong),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Center(
            child: TerminalAppearancePanel(
              width: 344,
              onMore: () {
                Navigator.of(context).pop();
                _showNavDrawer(NavDrawer.sectionSettings, group: 'terminal');
              },
            ),
          ),
        ),
      ),
    );
  }

  /// 抽屉入口：功能板块全部覆盖在终端之上，终端尺寸一寸不让。
  ///
  /// [group] 是设置分区里要直接摊开的那一组 —— 配色浮层的「更多」用它，
  /// 不再 push 一个整页设置出来。
  void _showNavDrawer(String section, {String? group}) {
    NavDrawer.show(
      context,
      section: section,
      initialGroup: group,
      onOpenHost: _openHostTab,
      onRunSnippet: _executeSnippet,
      onRunRunbook: _runRunbook,
    );
  }

  /// 唯一的溢出菜单：**去处置信** + **本终端能做的事**。
  ///
  /// 顶栏已有的开关（AI / SFTP / 监控 / 配色 / 字号）绝不在这里出现第二遍 ——
  /// 同一件事两个入口，用户只能靠记；记不住的就会点错，点错了就烦。
  /// 这里的项都是「点一次跳走或做完」，不存在需要先展开再选的两级结构。
  Widget _buildGridMenuButton() {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    // 横屏（只有平板）顶栏空间够、外观/SFTP/监控已放回顶栏，菜单里就不再重复这三项
    // （同一件事两个入口，见本方法开头的注释）。
    final topBarShowsPanels =
        !_isMobile || MediaQuery.orientationOf(context) == Orientation.landscape;
    final activeTab = ref.read(tp.terminalProvider).activeTab;
    final snippets = SnippetsDao.cached.toList();
    final auditToday = AuditLogsDao.getCachedRecentLogs(limit: 200)
        .where((l) => _isToday(l['timestamp'] as String?))
        .length;
    // 只给「菜单里会显示计数」的三项备读数。快捷命令 / 工作流已从菜单移出
    // （抽屉标签一键可达，且它们各自的内容已经在菜单下方有更直接的入口），
    // 留着 key 只会变成没人读的死数据。
    final counts = <String, String>{
      'drawer:${NavDrawer.sectionHosts}':
          UiText.count(HostsDao.cached.length, '台', 'hosts'),
      'drawer:${NavDrawer.sectionAudit}': L10n.str.ut_2596a43876(auditToday),
      // 组数跟着 kSettingsEntries 走：写死「8 组」的话，以后加一组就悄悄错了。
      'drawer:${NavDrawer.sectionSettings}':
          UiText.count(kSettingsEntries.length, '组', 'groups'),
    };
    // 尺寸按平台分档（WP5b）：桌面保持设计稿 .top-act 的 32×32 见方；手机
    // 放大到 40×40 触控目标（与 [_buildTopAct] 同一组常量，见
    // [kTopActMobileExtent] / [kTopActDesktopExtent]）。PopupMenuButton 走
    // IconButton，默认 48 的点击区会把 42px 顶栏撑开，所以必须显式压回。
    // 菜单落点：position 为 under 时 offset 是叠在按钮高度之后的「再往下偏移」，
    // 所以按钮从 32 长到 40 时菜单与按钮下沿的间距不变（36 − 默认 padding 垂直
    // 一半 8 = 28），不会被 40px 按钮盖住，桌面落点也保持原样。
    final actExtent = _isMobile ? kTopActMobileExtent : kTopActDesktopExtent;
    return PopupMenuButton<String>(
      tooltip: UiText.t('菜单', 'Menu'),
      color: tc.cardElevated,
      // v4 浮层材质：s3 底 + rFloat + line-strong（与主题 popupMenuTheme 同源），
      // Material 自绘浮影关闭，浮影只走 tc.shadowFloat 那一套。
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rFloat),
        side: BorderSide(color: tc.borderStrong),
      ),
      elevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      offset: const Offset(0, 36),
      position: PopupMenuPosition.under,
      constraints: const BoxConstraints(minWidth: 280, maxWidth: 320),
      style: IconButton.styleFrom(
        minimumSize: Size(actExtent, actExtent),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(Icons.more_horiz, color: tc.textSub, size: 16),
      onSelected: (value) async {
        if (value.startsWith('drawer:')) {
          // drawer:<section>[:<group>] —— 带组名时直接摊开对应设置组。
          final rest = value.substring(7);
          final split = rest.indexOf(':');
          if (split < 0) {
            _showNavDrawer(rest);
          } else {
            _showNavDrawer(rest.substring(0, split),
                group: rest.substring(split + 1));
          }
          return;
        }
        if (value.startsWith('page:')) {
          // 台账是独立工作区（整页表格），不是抽屉分区。
          context.push(value.substring(5));
          return;
        }
        if (value.startsWith('snippet:')) {
          final snippet = SnippetsDao.getCachedById(value.substring(8));
          if (snippet != null) _executeSnippet(snippet);
          return;
        }
        switch (value) {
          case 'act:focus':
            _toggleFocusMode();
            break;
          case 'act:cycle':
            _cycleAiPanelPosition();
            break;
          case 'act:reconnect':
            await _reconnect();
            break;
          case 'act:clear':
            _terminal?.write('\x1b[2J\x1b[H');
            break;
          case 'act:history':
            _showCommandHistory();
            break;
          case 'act:portforward':
            _showPortForwardDialog();
            break;
          case 'act:palette':
            _showCommandPalette();
            break;
          case 'act:appearance':
            _showAppearanceSheet();
            break;
          case 'act:sftp':
            _toggleSftpPanel();
            break;
          case 'act:monitor':
            final tab = ref.read(tp.terminalProvider).activeTab;
            if (tab != null) _toggleMonitorVisible(tab);
            break;
          // AI 会话组：桌面输入坞上方快捷工具栏与手机工具胶囊里的 6 个动作，
          // 在 ⋯ 菜单 / 命令面板（Ctrl K）里仍保留一份次级入口。
          case 'act:agentlog':
            _showAgentLogDialog(context);
            break;
          case 'act:sessionhistory':
            _showSessionHistoryPanel(context);
            break;
          case 'act:newsession':
            await _startNewSession();
            break;
          case 'act:websearch':
            final notifier = ref.read(agentProvider.notifier);
            notifier.toggleWebSearch();
            _showGoalHint(ref.read(agentProvider).isWebSearchEnabled
                ? l10n.ut_5f55be5f65
                : l10n.ut_921c3a3d3c);
            break;
          case 'act:runbooks':
            _showRunbookTemplates(tc);
            break;
          case 'act:orchestrator':
            ref.read(agentProvider.notifier).toggleOrchestratorMode();
            break;
        }
      },
      itemBuilder: (context) {
        final agent = ref.read(agentProvider);
        final aiOn = UiText.t('已开启', 'On');
        final aiOff = UiText.t('未开启', 'Off');
        return [
        // 前往组只留「菜单是唯一入口」或「带状态读数」的项。
        // 快捷命令 / 运维工作流不在这里：抽屉顶部标签一键可达，工作流底部面板
        // 也有自己的「管理」按钮指向同一个分区 —— 同一目的地三条路径，用户
        // 只能靠记。菜单省下来的两条高度让「本终端」组进得了首屏。
        _menuGroupLabel(tc, UiText.t('前往', 'Go to')),
        // 顶栏的命令面板按钮在手机上撤了（省 77dp 换标签区宽度），
        // 这里补一个入口：命令面板是它的替代品，也顺带是 Ctrl+K 的可视替身。
        if (_isMobile)
          _gridMenuItem('act:palette', Icons.search_rounded,
              UiText.t('命令面板 (Ctrl+K)', 'Command palette (Ctrl+K)')),
        _gridMenuItem('drawer:${NavDrawer.sectionHosts}', Icons.dns_outlined,
            UiText.t('主机管理', 'Hosts'),
            trailing: counts['drawer:${NavDrawer.sectionHosts}']),
        _gridMenuItem('drawer:${NavDrawer.sectionAudit}', Icons.history_rounded,
            UiText.t('审计日志', 'Audit log'),
            trailing: counts['drawer:${NavDrawer.sectionAudit}']),
        _gridMenuItem('drawer:${NavDrawer.sectionSettings}', Icons.tune_rounded,
            UiText.t('设置', 'Settings'),
            trailing: counts['drawer:${NavDrawer.sectionSettings}']),
        _gridMenuItem('page:/change-records', Icons.fact_check_outlined,
            UiText.t('变更台账', 'Change records')),
        _gridMenuItem('drawer:${NavDrawer.sectionSettings}:security',
            Icons.schedule_outlined, UiText.t('安全时段', 'Safe window'),
            trailing: ChangeWindowService.config.enabled
                ? '${ChangeWindowService.config.startHour.toString().padLeft(2, '0')}:00–'
                    '${ChangeWindowService.config.endHour.toString().padLeft(2, '0')}:00'
                : UiText.t('未启用', 'Off')),

        const PopupMenuDivider(height: 8),
        _menuGroupLabel(tc, UiText.t('本终端', 'This terminal')),
        _gridMenuItem(
            'act:reconnect', Icons.refresh_rounded, l10n.terminalReconnect),
        // 本地终端既没有可转发的 SSH 通道，点了必然失败，不如不出现
        if (activeTab != null && !activeTab.isLocal)
          _gridMenuItem('act:portforward', Icons.swap_horiz_rounded,
              UiText.t('端口转发', 'Port forwarding')),
        _gridMenuItem('act:history', Icons.history_rounded,
            '${UiText.t('命令历史', 'Command history')}  (Ctrl+Shift+H)'),
        // 移动端没有右键菜单，清屏只能留在这里
        if (_isMobile)
          _gridMenuItem('act:clear', Icons.cleaning_services_rounded,
              l10n.terminalClearScreen),
        // 顶栏撤下的两个面板开关：本地终端没有远端文件系统，SFTP 不出现
        if (!topBarShowsPanels && activeTab != null && !activeTab.isLocal)
          _gridMenuItem('act:sftp', Icons.folder_outlined,
              UiText.t('SFTP 文件面板', 'SFTP file panel')),
        if (!topBarShowsPanels && activeTab != null && activeTab.isConnected)
          _gridMenuItem('act:monitor', Icons.show_chart_rounded,
              _monitorVisibleFor(activeTab)
                  ? l10n.ut_c56382e3ee
                  : l10n.ut_55b60aaf25),

        // AI 会话组：桌面快捷工具栏（已恢复）与手机工具胶囊之外，⋯ 菜单
        // 再给一份稳定入口。联网搜索 / 多机编排是开关，尾注显示开/关。
        const PopupMenuDivider(height: 8),
        _menuGroupLabel(tc, UiText.t('AI 会话', 'AI session')),
        _gridMenuItem('act:agentlog', Icons.terminal_outlined,
            l10n.terminalAgentLog),
        _gridMenuItem('act:sessionhistory', Icons.history_outlined,
            l10n.terminalSessionHistory),
        _gridMenuItem('act:newsession', Icons.add_comment_outlined,
            l10n.sessionNew),
        _gridMenuItem(
            'act:websearch',
            Icons.travel_explore_rounded,
            UiText.t('联网搜索', 'Web search'),
            trailing: agent.isWebSearchEnabled ? aiOn : aiOff),
        _gridMenuItem('act:runbooks', Icons.bolt_outlined,
            l10n.terminalRunbookTemplates),
        _gridMenuItem(
            'act:orchestrator',
            Icons.hub_outlined,
            agent.isOrchestratorMode
                ? l10n.orchExitMode
                : l10n.orchEnterMode,
            trailing: agent.isOrchestratorMode ? aiOn : aiOff),

        if (snippets.isNotEmpty) ...[
          const PopupMenuDivider(height: 8),
          _menuGroupLabel(tc, l10n.quickCommands),
          ...snippets.take(5).map(
              (s) => _gridMenuItem('snippet:${s.id}', Icons.terminal, s.name)),
        ],

        const PopupMenuDivider(height: 8),
        _menuGroupLabel(tc, UiText.t('视图', 'View')),
        // 顶栏的外观浮层在竖屏手机上撤了：它是「设一次就不碰」的低频项，
        // 但带实时预览，所以整块搬进底部弹层，不降级成设置页里的下拉框。
        // 横屏顶栏已有外观按钮，这里不再重复。
        if (!topBarShowsPanels)
          _gridMenuItem('act:appearance', Icons.palette_outlined,
              UiText.t('终端配色与字号', 'Terminal colors & font size')),
        _gridMenuItem('act:focus', Icons.fullscreen_rounded,
            UiText.t('专注模式', 'Focus mode'),
            trailing: UiText.t('终端全宽', 'Terminal only')),
        // 手机端 AI 面板方位随屏幕方向自动切换（见 _updateMobilePositionForActive），
        // 不提供手动切换入口。
        if (!_isMobile && activeTab != null)
          _gridMenuItem('act:cycle', Icons.view_sidebar_outlined,
              UiText.t('切换 AI 面板位置', 'Move AI panel'),
              trailing: UiText.t('右 / 底', 'right / bottom')),
        ];
      },
    );
  }

  PopupMenuItem<String> _menuGroupLabel(ThemeColors tc, String label) {
    return PopupMenuItem<String>(
      enabled: false,
      height: 26,
      child:
          Text(label, style: TextStyle(fontSize: fMicro, color: tc.textMuted)),
    );
  }

  PopupMenuItem<String> _gridMenuItem(String value, IconData icon, String label,
      {String? trailing}) {
    final tc = ThemeColors.of(context);
    return PopupMenuItem<String>(
      value: value,
      height: 38,
      child: Row(
        children: [
          Icon(icon, size: 14, color: tc.textSub),
          const SizedBox(width: 9),
          Expanded(
            child: Text(label,
                style: TextStyle(fontSize: fSmall, color: tc.textMain)),
          ),
          if (trailing != null)
            Text(trailing,
                style: TextStyle(fontSize: fMicro, color: tc.textMuted)),
        ],
      ),
    );
  }

  static bool _isToday(String? rawIso) {
    final t = rawIso == null ? null : DateTime.tryParse(rawIso);
    if (t == null) return false;
    final local = t.toLocal();
    final now = DateTime.now();
    return local.year == now.year &&
        local.month == now.month &&
        local.day == now.day;
  }

  /// 右栏 ↔ 底部 两态切换（悬浮模式已移除）。
  void _cycleAiPanelPosition() {
    final tab = ref.read(tp.terminalProvider).activeTab;
    final tabId = tab?.id;
    final next = _aiPanelPositionFor(tabId) == _AiPanelPosition.right
        ? _AiPanelPosition.bottom
        : _AiPanelPosition.right;
    setState(() {
      _setAiPanelPosition(tabId, next);
      // 切到某个方位即视为想用它：直接展开，避免「点了没反应」。
      if (!_isFocusModeFor(tabId)) _setAiPanelVisible(tabId, true);
    });
  }

  /// 顶栏 SFTP 开关：移动端没有桌面分栏，跳整页。
  void _toggleSftpPanel() {
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab == null || tab.isLocal) return;
    if (_isMobile) {
      context.push('/sftp/${tab.hostId}');
      return;
    }
    setState(
        () => _tabSftpVisible[tab.id] = !(_tabSftpVisible[tab.id] ?? false));
  }

  /// 单个 Tab 项（连接名称 + 关闭x）— 使用独立 widget 避免 hover 触发整页 rebuild
  Widget _buildTabItem(
      tp.TerminalTab tab, bool isActive, tp.TerminalState terminalState) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    return TabItemWidget(
      tab: tab,
      isActive: isActive,
      tc: tc,
      // v4 §5：运行中标签的连接点用 run 旋转环（后台 tab 的 Agent 也在跑，
      // isRunningFor 以 tab 自己的 scope 为准，不看活跃 tab）。
      running: ref.read(agentProvider.notifier).isRunningFor(tab.id),
      onTap: () {
        ref.read(tp.terminalProvider.notifier).setActiveTab(tab.id);
        _switchToTab(tab);
      },
      onClose: () async {
        // 小白用户误触关闭按钮时提示：如果正在运行任务，先确认
        final agentState = ref.read(agentProvider);
        // 编排模式运行中：编排可能涉及任意已连接 host，关闭任一 tab 都会
        // 让该 host 的 executor 变成陈旧引用，导致编排误报"未连接"。
        // 直接拦截，要求用户先等编排完成或取消编排。
        if (agentState.isOrchestratorMode && agentState.isRunning) {
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(l10n.orchAgentRunning),
              behavior: SnackBarBehavior.floating,
            ),
          );
          return;
        }
        // 每个 tab 的 Agent 独立运行；关闭后台 tab 也可能取消它自己的任务
        final tabAgentRunning =
            ref.read(agentProvider.notifier).isRunningFor(tab.id);
        if (tabAgentRunning) {
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(l10n.terminalTaskRunning),
              content: Text(l10n.terminalCloseTabConfirm),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(l10n.commonCancel)),
                TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(l10n.close)),
              ],
            ),
          );
          if (confirmed != true) return;
        }
        await _removeTab(tab);
      },
    );
  }

  /// 关闭标签并清理页面侧的 per-tab 状态（tab 项的 x 与连接失败视图共用）
  Future<void> _removeTab(tp.TerminalTab tab) async {
    ref.read(chatProvider.notifier).removeTab(tab.id, hostId: tab.hostId);
    ref.read(agentProvider.notifier).removeTab(tab.id, hostId: tab.hostId);
    _tabAiInputText.remove(tab.id);
    _tabExecutingCommand.remove(tab.id);
    _tabExecutedCommands.remove(tab.id);
    _tabPendingConfirm.remove(tab.id);
    _tabTerminals.remove(tab.id);
    _tabCommandTrackers.remove(tab.id);
    _tabBlockTrackers.remove(tab.id)?.dispose();
    _disposeTabPanes(tab.id);
    _sessionRecorders.remove(tab.id)?.close();
    _portForwardServices.remove(tab.id)?.dispose();
    _tabOutputSubscriptions.remove(tab.id)?.cancel();
    _tabChatOutputSubscriptions.remove(tab.id)?.cancel();
    _discardChatOutput(tab.id);
    _discardTermWrite(tab.id);
    _forgetPtyResize(tab.id);
    _chatScrollControllers.remove(tab.id)?.dispose();
    _tabShowScrollToBottom.remove(tab.id);
    _tabAutoScroll.remove(tab.id);
    _monitorServices.remove(tab.id)?.reset();
    _tabMonitorVisible.remove(tab.id);
    _tabAiPanelVisible.remove(tab.id);
    _tabAiPanelPosition.remove(tab.id);
    _tabAiPanelWidth.remove(tab.id);
    // 只从表里摘掉，不在这里 dispose：手势是异步收尾的，同一个标签被另一根
    // 手指同时关闭时，在途的 onPanUpdate/onPanEnd 还会写这条 notifier ——
    // dispose 后的 ValueNotifier 赋值会在 debug 触发断言（ChangeNotifier
    // notifyListeners 的 debugAssertNotDisposed）。统一在页面 dispose 释放。
    _tabPanelDragWidth.remove(tab.id);
    _tabSftpVisible.remove(tab.id);
    await ref.read(tp.terminalProvider.notifier).closeTab(tab.id);
    if (!mounted) return;
    final newActiveTab = ref.read(tp.terminalProvider).activeTab;
    if (newActiveTab != null) {
      _switchToTab(newActiveTab);
    }
    if (ref.read(tp.terminalProvider).tabs.isEmpty) {
      _connectLocalTerminal();
    }
  }

  /// "+" 新标签按钮（v4 `.tab.add`：34 宽、满高 42、纯 "+" 无描边）。
  Widget _buildAddTabButton() {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    // 移动端仍保持 ≥40dp 触控目标（R6 硬规则），桌面按设计稿 34 宽。
    final width = _isMobile ? kTopActMobileExtent : kAddTabWidth;
    return Tooltip(
      message: l10n.terminalNewConnection,
      child: _clickable(
        onTap: _showAddHostDialog,
        child: SizedBox(
          width: width,
          height: _kTopBarHeight,
          child: Center(
            child: Icon(Icons.add, size: 14, color: tc.textMuted),
          ),
        ),
      ),
    );
  }

  /// P0-1: AI 面板展开/收起按钮（只影响当前 tab）
  /// 顶栏动作按钮（设计稿 `.top-act`）：纯图标、8px 圆角。
  ///
  /// 为什么去掉文字标签：设计稿右侧动作组是「菜单 / AI / SFTP / 监控」四个
  /// 同尺寸图标，标签文字会把按钮撑成 60~70px 的胶囊，一排下来比标签区还宽。
  /// 语义交给图标 + 悬浮提示，激活态统一为「品牌青字 + 10% 青底 + 发丝边」。
  ///
  /// 尺寸按平台分档（WP5b）：桌面保持设计稿 32×32（[kTopActDesktopExtent]）；
  /// 手机放大到 40×40（[kTopActMobileExtent]）以满足触控最小目标，顶栏本身
  /// 仍是 `_kTopBarHeight` = 42 不变。视觉与交互都在 [_TopActButton] 里。
  Widget _buildTopAct({
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    bool active = false,
  }) {
    return _TopActButton(
      icon: icon,
      tooltip: tooltip,
      onTap: onTap,
      active: active,
      extent: _isMobile ? kTopActMobileExtent : kTopActDesktopExtent,
    );
  }

  Widget _buildAIPanelToggleButton() {
    final l10n = AppLocalizations.of(context)!;
    final tabId = ref.read(tp.terminalProvider).activeTab?.id;
    final visible = _effectiveAiVisible(tabId);

    return _buildTopAct(
      icon: visible ? Icons.auto_awesome : Icons.auto_awesome_outlined,
      tooltip:
          visible ? l10n.terminalCollapseAIPanel : l10n.terminalExpandAIPanel,
      active: visible,
      onTap: () => setState(() => _setAiPanelVisible(tabId, !visible)),
    );
  }

  /// SFTP 面板开关按钮。
  ///
  /// 设计稿把 SFTP 与 AI 并列成两个常驻开关：两者永远正交（AI 在右→SFTP 在下，
  /// AI 在下/收起→SFTP 在右），所以入口必须一眼可见，不能只藏在网格菜单里。
  /// 本地终端没有远端文件系统，按钮置灰。
  Widget _buildSftpToggleButton() {
    final tab = ref.read(tp.terminalProvider).activeTab;
    final canShow = tab != null && !tab.isLocal;
    final on = tab != null && (_tabSftpVisible[tab.id] ?? false);
    return _buildTopAct(
      icon: on ? Icons.folder_rounded : Icons.folder_outlined,
      // 置灰了就得说清为什么 —— 一个点不动又不解释的按钮，用户只会反复点。
      // 也不在这里写「与 AI 正交」这类布局算法说明，用户不需要知道。
      tooltip: !canShow
          ? UiText.t('SFTP 仅远程会话可用', 'SFTP available on remote sessions only')
          : on
              ? UiText.t('关闭 SFTP 面板', 'Close SFTP panel')
              : UiText.t('SFTP 文件面板', 'SFTP file panel'),
      onTap: canShow ? _toggleSftpPanel : null,
      active: on,
    );
  }

  /// 服务器监控面板开关按钮（终端下方横幅，只影响当前 tab）
  Widget _buildMonitorToggleButton() {
    final activeTab = ref.read(tp.terminalProvider).activeTab;
    final canShow = activeTab != null && activeTab.isConnected;
    final isOn = activeTab != null && _monitorVisibleFor(activeTab);
    final l10n = AppLocalizations.of(context)!;

    return _buildTopAct(
      // 设计稿这一格是纯波形（activity），monitor_heart 带一个外框，
      // 缩到 15px 后和「面板」类图标糊在一起，认不出是监控。
      icon: Icons.show_chart_rounded,
      tooltip: isOn
          ? l10n.terminalCollapseMonitorPanel
          : l10n.terminalExpandMonitorPanel,
      active: isOn,
      onTap: canShow ? () => _toggleMonitorVisible(activeTab) : null,
    );
  }

  /// 指定 tab 的监控横幅开/关，同步 host 级默认值供后续新 tab 继承。
  ///
  /// 收 tab 而不是读 activeTab：横幅是跟着某个 tab 渲染的，收起它的 × 必须作用在
  /// 那个 tab 上（见 R3，活动 tab 不等于归属 tab）。
  void _toggleMonitorVisible(tp.TerminalTab tab) {
    final next = !_monitorVisibleFor(tab);
    final hostKey = tab.isLocal ? 'local' : tab.hostId;
    setState(() {
      _tabMonitorVisible[tab.id] = next;
      // 同步 host 默认值，供之后新开的 tab 继承；已有 tab 不受影响
      if (next) {
        _monitorDefaultVisibleHosts.add(hostKey);
      } else {
        _monitorDefaultVisibleHosts.remove(hostKey);
      }
    });
    SettingsDao.set('monitorVisibleHosts', _monitorDefaultVisibleHosts.toList());
  }

  /// 获取或创建当前 tab 对应的监控服务
  ServerMonitorService? _getOrCreateMonitorService(tp.TerminalTab? tab) {
    if (tab == null || !tab.isConnected) return null;
    final key = tab.id;
    var svc = _monitorServices[key];
    final executor = tab.isLocal ? tab.localService : tab.service;
    if (svc == null) {
      svc = ServerMonitorService(executor: executor, isLocal: tab.isLocal);
      _monitorServices[key] = svc;
    } else if (svc.executor != executor) {
      // 服务实例变了（重连），重置历史
      svc.reset();
      _monitorServices[key] =
          ServerMonitorService(executor: executor, isLocal: tab.isLocal);
      svc = _monitorServices[key]!;
    }
    return svc;
  }

  // ==================== 连接阶段视图 ====================

  /// 活动标签处于"终端还不存在"的阶段时返回覆盖层，其余阶段返回 null
  /// 重连中的标签走 null 分支，刚读到的输出不会因为重连而凭空消失
  Widget? _buildConnectionPlaceholder(tp.TerminalTab? tab) {
    if (tab == null) {
      final notice = _placeholderError;
      if (notice != null) return _buildNoticeView(notice);
      // 平台上没有本地 PTY（Android/iOS）时空态不能停在「连接中」转圈——
      // 那是在等一次永远不会发起的连接
      if (!LocalTerminalService.isSupported) {
        return _buildEmptyConnectionsView();
      }
      return _buildConnectingView(null);
    }
    switch (tab.status) {
      case tp.TabStatus.connecting:
        return _buildConnectingView(tab);
      case tp.TabStatus.failed:
        return _buildTabErrorView(tab);
      case tp.TabStatus.connected:
      case tp.TabStatus.reconnecting:
      case tp.TabStatus.lost:
        return null;
    }
  }

  /// 过渡视图：标签注册后、底层建连返回前占住主区
  Widget _buildConnectingView(tp.TerminalTab? tab) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final hostId = tab?.hostId ?? widget.hostId;
    final host = (hostId == null || hostId == 'local')
        ? null
        : HostsDao.getCachedById(hostId);
    final name = tab?.title ?? host?.name ?? '';
    return Container(
      key: const ValueKey('tab-connecting'),
      // 与终端本体同一套配色，避免「切到 Dracula 后连接中闪一下内置底色」
      color: resolveTerminalTheme(
        paletteId: ref.watch(
            settingsProvider.select((s) => s['terminalPalette'] as String?)),
        isLight: tc.isLight,
      ).background,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2, color: tc.brand),
          ),
          const SizedBox(height: 12),
          Text(l10n.terminalConnecting(name),
              style: TextStyle(color: tc.textSub, fontSize: fBody)),
          if (host != null) ...[
            const SizedBox(height: 4),
            Text(
              '${host.username}@${host.host}:${host.port}',
              style: TextStyle(
                  color: tc.textMuted,
                  fontSize: fMicro,
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback),
            ),
          ],
        ],
      ),
    );
  }

  /// 首连失败视图：整块占据主区，说明原因并给出重试/编辑/关闭出路
  Widget _buildTabErrorView(tp.TerminalTab tab) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    // 带键的已知消息按当前语言重新取词：失败瞬间冻结的文本会在切换语言后
    // 继续显示旧语言（真机实测：英文环境失败 → 切中文仍是英文）
    final errorText = tab.errorL10nKey == 'terminalLocalStartFailed'
        ? l10n.terminalLocalStartFailed
        : (tab.connectionError ?? l10n.connectionFailedHint);
    return Container(
      key: const ValueKey('tab-connect-failed'),
      color: tc.bg,
      padding: const EdgeInsets.all(32),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.wifi_tethering_error_rounded,
                  size: 40, color: tc.error),
              const SizedBox(height: 12),
              Text(
                '${l10n.connectionFailed} · ${tab.title}',
                style: TextStyle(color: tc.textSub, fontSize: fBody),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Flexible(
                // 底层异常可能很长，允许滚动和复制，别把它截成看不懂的半句
                child: SingleChildScrollView(
                  child: SelectableText(
                    errorText,
                    style: TextStyle(color: tc.error, fontSize: fSmall),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  ElevatedButton(
                    onPressed: _reconnect,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: tc.brand,
                      foregroundColor: tc.onAccent,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 10),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(rMedium)),
                    ),
                    child: Text(l10n.retry,
                        style: const TextStyle(fontSize: fBody)),
                  ),
                  // 本地标签没有可编辑的主机配置：/host/edit/local 打开的是
                  // 空白 SSH 编辑表单，保存会凭空造出一台叫 "local" 的服务器。
                  if (!tab.isLocal)
                    OutlinedButton(
                      onPressed: () => context.push('/host/edit/${tab.hostId}'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: tc.textSub,
                        side: BorderSide(color: tc.border),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20, vertical: 10),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(rMedium)),
                      ),
                      child: Text(l10n.edit,
                          style: const TextStyle(fontSize: fBody)),
                    ),
                  OutlinedButton(
                    onPressed: () => _removeTab(tab),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: tc.textSub,
                      side: BorderSide(color: tc.border),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 10),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(rMedium)),
                    ),
                    child: Text(l10n.close,
                        style: const TextStyle(fontSize: fBody)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 无法归属到任何标签的提示（例如路由里的 hostId 已被删除）
  /// 无任何标签且平台不支持本地 PTY（Android/iOS）时的引导空态
  Widget _buildEmptyConnectionsView() {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    return Container(
      key: const ValueKey('tab-empty-connections'),
      color: tc.bg,
      padding: const EdgeInsets.all(32),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.dns_outlined, size: 40, color: tc.textMuted),
              const SizedBox(height: 12),
              Text(UiText.t('还没有打开的连接', 'No connection open'),
                  style: TextStyle(color: tc.textSub, fontSize: fBody)),
              const SizedBox(height: 4),
              Text(
                UiText.t('连接一台服务器开始使用', 'Connect to a server to get started'),
                style: TextStyle(color: tc.textMuted, fontSize: fSmall),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: _showAddHostDialog,
                style: ElevatedButton.styleFrom(
                  backgroundColor: tc.brand,
                  foregroundColor: tc.onAccent,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(rMedium)),
                ),
                icon: const Icon(Icons.add_circle_outline, size: 18),
                label: Text(l10n.terminalNewConnection,
                    style: const TextStyle(fontSize: fBody)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNoticeView(String message) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    return Container(
      key: const ValueKey('tab-notice'),
      color: tc.bg,
      padding: const EdgeInsets.all(32),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 40, color: tc.error),
            const SizedBox(height: 12),
            Text(message,
                style: TextStyle(color: tc.error, fontSize: fSmall),
                textAlign: TextAlign.center),
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: () {
                // WP5：「主机不存在」的「返回」就是返回上一页（服务器列表），
                // 不能退回本地终端——那会在用户以为还连着原来那台主机时
                // 悄悄开出一台本机终端，命令可能跑错机器。
                // 有可弹的路由就 pop；深链直接打开（无上一页）时回服务器列表；
                // 两者都没有（裸 Navigator 测试环境）才只清掉提示。
                final nav = Navigator.of(context);
                if (nav.canPop()) {
                  nav.maybePop();
                  return;
                }
                final router = GoRouter.maybeOf(context);
                if (router != null) {
                  router.go('/hosts');
                  return;
                }
                setState(() => _placeholderError = null);
              },
              style: OutlinedButton.styleFrom(
                foregroundColor: tc.textSub,
                side: BorderSide(color: tc.border),
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(rMedium)),
              ),
              child: Text(l10n.commonBack,
                  style: const TextStyle(fontSize: fBody)),
            ),
          ],
        ),
      ),
    );
  }

  /// 曾连接的标签处于断开/重连阶段时的角标（保留终端内容，只叠加提示）
  Widget _buildDisconnectedChip(tp.TerminalTab tab) {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    final retrying = tab.status == tp.TabStatus.reconnecting;
    final color = retrying ? tc.warn : tc.error;
    return _clickable(
      onTap: retrying ? null : _reconnect,
      borderRadius: BorderRadius.circular(rXSmall),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(rXSmall),
          border: Border.all(color: color.withValues(alpha: 0.3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (retrying)
              SizedBox(
                width: 11,
                height: 11,
                child:
                    CircularProgressIndicator(strokeWidth: 1.5, color: color),
              )
            else
              Icon(Icons.warning_amber_rounded, color: tc.error, size: 12),
            const SizedBox(width: 4),
            Text(
              retrying ? l10n.connecting : l10n.connectionInterrupted,
              style: TextStyle(
                  color: color, fontSize: fMicro, fontWeight: FontWeight.w500),
            ),
            if (!retrying) ...[
              const SizedBox(width: 4),
              Text(
                l10n.terminalReconnect,
                style: TextStyle(
                  color: tc.error,
                  fontSize: fMicro,
                  fontWeight: FontWeight.w600,
                  decoration: TextDecoration.underline,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Agent 面板的等待态：首连进行中或已失败时给出一句实话。
  /// 曾连接过的标签正在重连时返回 null —— 那会儿会话内容还在，值得留着看。
  Widget? _buildAgentWaitingView(tp.TerminalTab? tab) {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    final isConnecting = tab == null || tab.status == tp.TabStatus.connecting;
    final isFailed = tab?.status == tp.TabStatus.failed;
    if (!isConnecting && !isFailed) return null;

    final label = isFailed
        ? '${l10n.connectionFailed} · ${tab!.title}'
        : (tab == null ? l10n.connecting : l10n.terminalConnecting(tab.title));
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isConnecting)
              SizedBox(
                width: 18,
                height: 18,
                child:
                    CircularProgressIndicator(strokeWidth: 2, color: tc.brand),
              )
            else
              Icon(Icons.wifi_tethering_error_rounded,
                  size: 20, color: tc.error),
            const SizedBox(height: 10),
            Text(
              label,
              style: TextStyle(
                color: isFailed ? tc.error : tc.textSub,
                fontSize: fSmall,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            Text(
              isFailed
                  ? l10n.connectionFailedHint
                  : l10n.terminalInputHintDisconnected,
              style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  // ==================== AI 面板 ====================
  Widget _buildAIPanel(
      String? chatError, AgentState agentState, tp.TerminalTab? tab) {
    final tc = ThemeColors.of(context);

    return Container(
      // v4 `.ai{background:var(--canvas)}`：面板与窗口底同色（canvas），不再
      // 用浮层档 s3（#171D1C）。之前整列是比终端底亮两档的灰块，右栏像一张
      // 浮在窗口上的大卡片，和方案页「canvas 底 + 细发丝线分区」完全相反。
      // 面板自己不再画上边线：顶栏下边线已经在上面了，再画一条会叠成双线。
      color: tc.bg,
      child: Column(
        children: [
          // 会话压缩中横幅
          if (agentState.isCompacting) _buildCompactingBanner(tc),
          // 面板头（v4 `.ai-head`）：星标 + 「AI 会话」+ 状态徽标 + 模型 chip。
          //
          // 移动端整行不渲染：模型 chip 只在 >560dp 宽才显示（输入框下方已有
          // 模型 chip），切换方位/收起也只给桌面端，手机上这 46dp 纯装饰。
          if (!_isMobile) _buildAiPanelHead(agentState),
          // 等待确认的常驻条（§8.2/E-1）
          //
          // WP5：手机竖屏下批准条已经钉在底栏（同一命令 + 取消/确认），再加上
          // 运行条的暂停/停止和 40dp 按钮后，顶部这条同义横幅会让 AI 面板
          // 溢出 53px（360×780 实测），聊天视口被挤到 100px 以下。底部批准条
          // 在场时（_pendingConfirmForBar 非空，与 layers.approvalBar 同口径）
          // 就不画顶部这条；桌面端与没有底部批准条的场景不变。
          if (agentState.isWaitingConfirm &&
              !(_isMobile && _pendingConfirmForBar(agentState, tab) != null))
            _buildConfirmWaitBar(agentState, tc),
          // 目标横幅已下移到输入框之上（见 _buildBottomBar），与参考图顺序一致：
          // 清单 → 目标 → 输入 → 底边指标。这里不再渲染，避免同屏两条目标行。
          // 消息列表 + 回到底部按钮
          //
          // v4 `.ai-body`：整块消息区铺 24px 细网格底（`--grid` 3% 白），
          // 网格在内容之下、透过透明底的卡片与空态可见 —— 与面板头/输入坞
          // 的纯色面形成层次。之前网格只铺在回答卡片里（WP2），卡内卡外
          // 网格原点不同、相邻卡片还会错位；现在统一铺在整块 body 上。
          Expanded(
            child: GridBackground(
              child: Stack(
                children: [
                  _buildAgentChatList(agentState, tab),
                  // 回到底部按钮
                  if (_tabShowScrollToBottom[tab?.id] ?? false)
                    Positioned(
                      right: _kAiPanelHPad,
                      bottom: 10,
                      child: _clickable(
                        onTap: _scrollChatToBottomManual,
                        borderRadius: BorderRadius.circular(rXSmall),
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color: tc.cardElevated,
                            borderRadius: BorderRadius.circular(rXSmall),
                            border: Border.all(color: tc.border),
                            boxShadow: [
                              BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.3),
                                  blurRadius: 6),
                            ],
                          ),
                          child: Icon(Icons.keyboard_arrow_down,
                              size: 18, color: tc.textSub),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // 错误
          if (chatError != null || agentState.error != null)
            _buildErrorBanner(chatError ?? agentState.error),
        ],
      ),
    );
  }

  /// 等待确认的常驻提示条（§8.2/E-1）
  ///
  /// 问题原貌：确认按钮长在时间线的命令块里，而时间线会滚动。用户滚去别处、
  /// 切个页面再回来，任务可能已经被 10 分钟超时自动取消，屏幕上只剩一条
  /// 失败记录 —— 不知道在等什么、等了多久、为什么没了。
  ///
  /// 这条挂在面板顶部（`Expanded` 之外），滚动不影响它；顺手把"超时会怎样"
  /// 写出来（E-3 的一半：让用户知道被取消是可以重新发起的）。
  Widget _buildConfirmWaitBar(AgentState agentState, ThemeColors tc) {
    final command = (agentState.pendingConfirmCommand ?? '').trim();
    final summary = command.length > 120 ? '${command.substring(0, 120)}…' : command;
    return Container(
      margin: const EdgeInsets.fromLTRB(_kAiPanelHPad, 10, _kAiPanelHPad, 0),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tc.warn.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: tc.warn.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.pending_actions, size: 14, color: tc.warn),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  UiText.t('等待你确认', 'Waiting for your confirmation'),
                  style: TextStyle(
                    color: tc.warn,
                    fontSize: fSmall,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              // WP5：改用 _clickable，Tab 可聚焦、Enter/Space 可激活；
              // 命中区 ≥ 40dp（README.md:66）。原来只是裸 GestureDetector +
              // 小内边距（约 22px 高），键盘走不到。
              _clickable(
                onTap: _scrollChatToBottomManual,
                borderRadius: BorderRadius.circular(rXSmall),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 40),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: tc.warn.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(rXSmall),
                    border: Border.all(color: tc.warn.withValues(alpha: 0.3)),
                  ),
                  child: Text(
                    UiText.t('定位到命令', 'Jump to command'),
                    style: TextStyle(
                      color: tc.warn,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (summary.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              summary,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: kMonoFontFamily,
                fontFamilyFallback: kMonoFontFallback,
                fontSize: fMicro,
                color: tc.textBody,
              ),
            ),
          ],
          const SizedBox(height: 3),
          Text(
            UiText.t(
              '10 分钟内未确认将自动取消（不是"你拒绝了"）；取消后可以重新发起。',
              'Auto-cancelled if not confirmed within 10 minutes (that is not a rejection); you can start it again afterwards.',
            ),
            style: TextStyle(color: tc.textSub, fontSize: fMicro),
          ),
        ],
      ),
    );
  }

  /// 面板头（v4 `.ai-head`）：
  /// `[绿星标 22] [AI 会话] [状态徽标?] ……… [模型 chip] [切换方位] [收起]`
  ///
  /// 高度 46、padding 左 14 右 8、下沿 1px `line`（不是发丝线）。
  /// 原先是狐狸头像 + 「AI 助手」+ 全圆角胶囊模型框，和方案页的工业仪表
  /// 头部不是同一套语言；现在换成方角星标 + 粗标题 + 等宽模型 chip + 状态徽标。
  Widget _buildAiPanelHead(AgentState agentState) {
    final tc = ThemeColors.of(context);
    final modelConfig = _currentModelConfig;
    // v4 `.ai-head` 的 `.chip.mono`：显示模型展示名（与选择器一致），
    // 查不到配置项时回退保存的原始名。
    final modelName = modelConfig == null
        ? null
        : AIModelSelectionService.findChoice(
                    ref.read(aiEndpointsProvider), modelConfig.id)
                ?.displayName ??
            modelConfig.name;
    final statusBadge = _aiHeadStatusBadge(agentState);
    return Container(
      height: 46,
      padding: const EdgeInsets.only(left: _kAiPanelHPad, right: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tc.border)),
      ),
      child: Row(
        // spaceBetween 而不是 Spacer()：Spacer 是 flex 1，会和 Flexible 平分
        // 剩余空间，宽面板里按钮就停在四分之三处。
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // 左组（星标 + 标题 + 状态徽标）与右组（模型 chip + 控件）各包一层
          // Flexible：面板拖窄时整组被压缩，组内标题/chip 走省略号，不会把
          // 「切换方位 / 收起」挤出可视区（见 test/ai_panel_head_overflow_test）。
          Flexible(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // v4 `.ai-mark`：22×22、方角 2、accent wash 底 + accent line 边 +
                // accent 色星形。它是静态的（不眨眼），不产生常驻重绘。
                Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: tc.accentBg,
                    borderRadius: BorderRadius.circular(rXSmall),
                    border: Border.all(color: tc.okLine),
                  ),
                  child: SparkGlyph(size: 13, color: tc.accent),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    // v4 标题：13px w700、字距 -.01em、t1 色。
                    UiText.t('AI 会话', 'AI session'),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                    style: TextStyle(
                        fontSize: 13,
                        letterSpacing: 13 * kTrackingTitle,
                        color: tc.textMain,
                        fontWeight: FontWeight.w700),
                  ),
                ),
                if (statusBadge != null) ...[
                  const SizedBox(width: 8),
                  statusBadge,
                ],
              ],
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (modelName != null &&
                  MediaQuery.sizeOf(context).width > 560)
                Flexible(
                  child: Container(
                    // v4 `.chip.mono`：高 22、方角 2、等宽 10.5、line 边、t3 色。
                    // 220 宽够放「deepseek-v4.1-flash-1214_gyrx」这类 28 字符
                    // 长模型名（默认 436 面板内完整显示）；面板拖窄时外层
                    // Flexible 仍会把它压缩并走省略号。
                    height: 22,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    constraints: const BoxConstraints(maxWidth: 220),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(rXSmall),
                      border: Border.all(color: tc.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            modelName,
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 10.5,
                              letterSpacing: 10.5 * 0.02,
                              color: tc.textSub,
                              fontFamily: kMonoFontFamily,
                              fontFamilyFallback: kMonoFontFallback,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              _buildAiHeadControls(ref.read(tp.terminalProvider).activeTab?.id),
            ],
          ),
        ],
      ),
    );
  }

  /// 面板头的状态徽标：只在有任务态时出现（与设计稿一致 —— 空闲不出徽标，
  /// 运行中 `run 执行中`、等待确认 `warn 等待确认`、完成 `ok 已完成`）。
  /// 文案全部走现有本地化键，不写死中英文；运行中/思考中映射到 run 色，
  /// 失败/取消/暂停按语义落到 error/waiting/untested。
  Widget? _aiHeadStatusBadge(AgentState agentState) {
    final l10n = AppLocalizations.of(context)!;
    switch (agentState.status) {
      case AgentStatus.idle:
        return null;
      case AgentStatus.thinking:
        return StatusBadge(
          state: InstrumentState.running,
          label: l10n.agentUiThinking,
          dense: true,
        );
      case AgentStatus.executing:
        return StatusBadge(
          state: InstrumentState.running,
          label: l10n.agentUiExecuting,
          dense: true,
        );
      case AgentStatus.waitingConfirm:
        return StatusBadge(
          state: InstrumentState.waiting,
          label: l10n.agentUiWaitingConfirm,
          dense: true,
        );
      case AgentStatus.completed:
        return StatusBadge(
          state: InstrumentState.done,
          label: l10n.agentUiCompleted,
          dense: true,
        );
      case AgentStatus.failed:
        return StatusBadge(
          state: InstrumentState.blocked,
          label: l10n.agentUiFailed,
          dense: true,
        );
      case AgentStatus.cancelled:
        return StatusBadge(
          state: InstrumentState.untested,
          label: l10n.agentUiCancelled,
          dense: true,
        );
      case AgentStatus.paused:
        return StatusBadge(
          state: InstrumentState.waiting,
          label: l10n.agentUiPaused,
          dense: true,
        );
    }
  }

  /// AI 面板头右侧的微型控件：会话历史 + 切换方位（右 ↔ 下）+ 收起。
  ///
  /// v4 `.ai-head` 的 `.iconbtn`：28×28 方角 2、t3 图标。只在桌面端调用
  /// （移动端整行不渲染）。
  Widget _buildAiHeadControls(String? tabId) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final position = _aiPanelPositionFor(tabId);
    // 图标表示「点击后切换到的目标方位」：在底 → 显示右(垂直分割)；在右 → 显示底(水平分割)。
    final icon = position == _AiPanelPosition.bottom
        ? Icons.vertical_split_outlined
        : Icons.horizontal_split_rounded;

    Widget act(IconData ic, String tip, VoidCallback onTap) {
      return Tooltip(
        message: tip,
        waitDuration: const Duration(milliseconds: 500),
        child: _clickable(
          onTap: onTap,
          borderRadius: BorderRadius.circular(rXSmall),
          child: Container(
            width: 28,
            height: 28,
            margin: const EdgeInsets.only(left: 2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(rXSmall),
            ),
            child: Icon(ic, size: 15, color: tc.textSub),
          ),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // v4 `.ai-head` 的 `.iconbtn(s-history)`：会话历史紧挨模型 chip。
        act(Icons.history_rounded, l10n.terminalSessionHistory,
            () => _showSessionHistoryPanel(context)),
        act(icon, UiText.t('切换面板位置（右 / 下）', 'Move panel (right / bottom)'),
            _cycleAiPanelPosition),
        act(Icons.close_rounded, l10n.terminalCollapseAIPanel,
            () => setState(() => _setAiPanelVisible(tabId, false))),
      ],
    );
  }

  /// 会话压缩中横幅
  Widget _buildCompactingBanner(ThemeColors tc) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.symmetric(
          horizontal: _kAiPanelHPad, vertical: 8),
      decoration: BoxDecoration(
        color: tc.brandBg,
        border: Border(
          bottom: BorderSide(color: tc.brand.withValues(alpha: 0.3)),
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 1.5, color: tc.brand),
          ),
          const SizedBox(width: 8),
          Text(
            L10n.str.compacting,
            style: TextStyle(
              color: tc.brand,
              fontSize: fSmall,
              fontWeight: FontWeight.w500,
            ),
          ),
          const Spacer(),
          Text(
            l10n.terminalCompactingHistory,
            style: TextStyle(color: tc.textSub, fontSize: fMicro),
          ),
        ],
      ),
    );
  }

  void _scrollChatToBottom() {
    if (!_autoScrollChat) return;
    // 流式期间 agent 状态每 120~150ms 变一次；若每次都 animateTo(200ms)，
    // 动画不断重启、永远跑不完，聊天列表会以满帧率持续 layout/paint。
    // 改为 150ms 尾随节流 + jumpTo：最多 ~6 次/秒瞬时滚动，无动画帧开销。
    if (_chatScrollThrottle != null) return;
    _chatScrollThrottle = Timer(const Duration(milliseconds: 150), () {
      _chatScrollThrottle = null;
      if (!mounted || !_autoScrollChat) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 延迟回调里重新查表：节流窗口内 tab 可能已关闭、controller 已
        // dispose，捕获旧引用再访问 hasClients 会抛"use after dispose"
        if (!mounted || !_autoScrollChat || _currentTabId == null) return;
        final controller = _chatScrollControllers[_currentTabId!];
        if (controller == null || !controller.hasClients) return;
        controller.jumpTo(controller.position.maxScrollExtent);
      });
    });
  }

  /// 用户点击"回到底部"按钮：恢复自动滚动并滚到底部
  void _scrollChatToBottomManual() {
    _autoScrollChat = true;
    final controller =
        _currentTabId == null ? null : _chatScrollControllers[_currentTabId];
    if (controller == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (controller.hasClients) {
        controller.animateTo(
          controller.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  // ==================== 轮次骨架 ====================

  /// 一轮的分隔线：`● 第 3 轮  24 条命令 · 1 失败 ─────────`
  ///
  /// 12 轮堆叠时，用户要能一眼看出"这一段是哪一轮、有多大"，否则滚动全靠
  /// 用户消息卡片当路标；命令数/失败数也给历史轮一个成本感。
  Widget _buildTurnAnchor(int number, String? stats, ThemeColors tc) {
    final ui = AgentUiText.of(context);
    return Padding(
      // 锚点是"下一轮的开头"，不是上一轮的结尾：上面只留一档分隔，
      // 下面给足呼吸，避免它贴住紧随其后的用户消息。
      padding: const EdgeInsets.only(top: 6, bottom: 16),
      child: Row(
        children: [
          Container(
            width: 4,
            height: 4,
            margin: const EdgeInsets.only(right: 7),
            decoration: BoxDecoration(
              color: tc.textMuted.withValues(alpha: 0.8),
              shape: BoxShape.circle,
            ),
          ),
          Text(
            ui.turnLabel(number),
            style: TextStyle(
              color: tc.textSub,
              fontSize: fMicro,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
            ),
          ),
          if (stats != null) ...[
            const SizedBox(width: 8),
            Text(
              stats,
              style: TextStyle(color: tc.textMuted, fontSize: fMicro),
            ),
          ],
          const SizedBox(width: 10),
          Expanded(
            child: Container(height: 1, color: tc.hairline),
          ),
        ],
      ),
    );
  }

  /// 本轮回答的命令数与失败数；下一项不是 assistant（还在等模型）时返回 null
  String? _turnStats(List<ChatItem> items, int userIndex) {
    if (userIndex + 1 >= items.length) return null;
    final answer = items[userIndex + 1];
    if (answer.role != 'assistant') return null;
    // 单次遍历同时统计命令数与失败数（原来两次 where().length 各遍历一遍）
    var commands = 0;
    var failures = 0;
    for (final e in answer.events) {
      if (e.isCommand) commands++;
      if (e.isResult && e.success == false) failures++;
    }
    if (commands == 0 && failures == 0) return null;
    final ui = AgentUiText.of(context);
    return [
      if (commands > 0) ui.commandCallsCount(commands),
      if (failures > 0) ui.failureCount(failures),
    ].join(' · ');
  }

  // ==================== Agent 模式统一消息列表 ====================
  /// 空会话的引导块。
  ///
  /// 之前这里只有一行居中的灰字（复用输入框 placeholder 那条文案），在一整块
  /// 320px 宽的空面板里既没有视觉锚点、也没说清楚"这个框能干什么"。
  /// 改成「图标 + 一句定位 + 一句边界说明」，全部克制在 11~12px，
  /// AI 面板空态：身份说明 + 三个可点示例（WP4）。
  ///
  /// 示例文案用 UiText 三对已索引的只读查询（14 语言齐全）：不依赖主机 OS/已装
  /// 工具 —— 它们是「通用 shell 能跑的只读查询」，Windows 主机上模型会自行换等价
  /// 命令而不是照发（真实执行前仍会询问）。点击只填入、不发送，走
  /// [_putIntoAgentInput] 的既有链路；按 R3 用传入的 tab 寻址，不用 _currentTabId。
  Widget _buildAiEmptyState(tp.TerminalTab? tab) {
    return AiEmptyState(
      examples: [
        UiText.t('查看磁盘占用前十的目录', 'Show top 10 directories by disk usage'),
        UiText.t('查看内存占用最高的进程',
            'Show the top memory-consuming processes'),
        UiText.t('检查 nginx 配置是否有语法错误',
            'Check the nginx config for syntax errors'),
      ],
      onExampleTap: (text) => _putIntoAgentInput(tab, text),
    );
  }

  Widget _buildAgentChatList(AgentState agentState, tp.TerminalTab? tab) {
    final items = agentState.chatItems;
    // 终端还不存在的阶段（首连中/首连失败）不给上一标签的会话，也不提示"输入需求
    // 开始自动执行"——那时输入框是灰的，提示只会让人以为能直接问
    final waiting = _buildAgentWaitingView(tab);
    if (waiting != null) return waiting;
    if (items.isEmpty) {
      return _buildAiEmptyState(tab);
    }
    // 轮次骨架：一条 user 开启一轮，其后 assistant 的产出都属于这一轮。
    // 12 轮的会话原来没有任何分隔，滚动时找不到"这段是哪一轮"。
    final turnNumbers = List<int?>.filled(items.length, null);
    var turnCount = 0;
    for (var i = 0; i < items.length; i++) {
      if (items[i].role == 'user') {
        turnCount++;
        turnNumbers[i] = turnCount;
      }
    }

    // 整块列表共用一个 SelectionArea：Markdown 的每段、命令卡、输出卡都是
    // 独立 Text 组件，若各自用 SelectableText 就只能一次选中一段。
    return SelectionArea(
      child: ListView.builder(
        controller: _chatControllerFor(tab?.id ?? _currentTabId ?? ''),
        // 列表项自己已包 RepaintBoundary；ListView 默认还会再包一层，
        // 每项两层隔离层只增加合成开销，这里关掉默认的那层。
        addRepaintBoundaries: false,
        // 两侧留白与下方底栏对齐：内容贴着面板边缘时，11px 小字 + 细边框
        // 会显得拥挤，留出一档呼吸空间也让卡片左边缘和输入框左边缘齐平。
        // v4 `.ai-body{padding:12px 14px 0}`：水平 14，与 `.dock` 的左右 14 同列。
        padding: const EdgeInsets.fromLTRB(_kAiPanelHPad, 10, _kAiPanelHPad, 10),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          final isLast = index == items.length - 1;
          final turnNo = turnNumbers[index];
          final turnGoal = item.role == 'assistant' &&
                  index > 0 &&
                  items[index - 1].role == 'user'
              ? items[index - 1].content
              : null;
          // RepaintBoundary：流式时只有最后一条消息在变，已定型消息不必跟着重绘
          return RepaintBoundary(
            key: ValueKey('agent_${item.role}_$index'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 单轮会话不加锚点：只有一个"第 1 轮"没有导航价值
                if (turnNo != null && turnCount > 1)
                  _buildTurnAnchor(
                    turnNo,
                    _turnStats(items, index),
                    ThemeColors.of(context),
                  ),
                _buildMessageBubble(
                  role: item.role,
                  content: item.content,
                  events: item.events,
                  streamingContent: item.streamingContent,
                  turnGoal: turnGoal,
                  isLoading: item.isStreaming && isLast && agentState.isRunning,
                  // 原生推理只在跑动中展示；任务结束就收起，不占历史空间
                  liveReasoning: isLast && agentState.isRunning
                      ? agentState.liveReasoning
                      : '',
                  tab: tab,
                  showAutoExecute: true,
                  isAgentRunning: agentState.isRunning,
                  // 引擎真正在跑命令/工具时才给时间线"运行中"信号。
                  // executingCommand 只是手动播放的 800ms 状态，引擎执行从不设置它。
                  isAgentExecuting: isLast &&
                      agentState.isRunning &&
                      _isEngineExecutePhase(agentState.currentTask?.phase),
                  // 只有最后一条消息可能是"当前等待的询问"；历史消息里的旧询问不能
                  // 跟着变成可点，否则用户会误答一个早已结束的问题。
                  isWaitingChoice: agentState.isWaitingChoice && isLast,
                  pendingOptions: agentState.isWaitingChoice && isLast
                      ? agentState.pendingOptions
                      : const [],
                  enginePendingConfirm:
                      isLast ? agentState.pendingConfirmCommand : null,
                  pendingChangePlan:
                      isLast ? agentState.pendingChangePlan : null,
                  // 历史回合只在"最近一轮"里保留展开态；旧回合收起过程与清单
                  isLastTurn: isLast,
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // ==================== Markdown 预处理 ====================
  /// 将单个换行转为 Markdown 硬换行（带缓存）
  /// 单段 Markdown 文本的缓存上限：流式中间态会远超这个长度，
  /// 缓存它们既不会再命中，也会让缓存常驻一堆大字符串。
  static const int _maxCachedMarkdownChars = 32768;

  String _preprocessMarkdown(String text) {
    if (text.length > _maxCachedMarkdownChars) {
      return _preprocessMarkdownInternal(text);
    }
    if (_markdownCache.containsKey(text)) {
      return _markdownCache[text]!;
    }
    final result = _preprocessMarkdownInternal(text);
    _markdownCache[text] = result;
    // 限制缓存大小
    if (_markdownCache.length > 100) {
      _markdownCache.remove(_markdownCache.keys.first);
    }
    return result;
  }

  /// 内部实现：将单个换行转为 Markdown 硬换行（两个空格+换行），
  /// 让 MarkdownBody 正确显示换行，而不把单换行当空格。
  /// 保持代码块内的换行不变。
  String _preprocessMarkdownInternal(String text) {
    final buffer = StringBuffer();
    var inCodeBlock = false;
    final lines = text.split('\n');

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];

      // 检测代码块边界
      if (line.trimLeft().startsWith('```')) {
        inCodeBlock = !inCodeBlock;
        buffer.write(line);
        if (i < lines.length - 1) buffer.write('\n');
        continue;
      }

      if (inCodeBlock) {
        // 代码块内保持原样
        buffer.write(line);
        if (i < lines.length - 1) buffer.write('\n');
      } else {
        // 代码块外：检查下一行
        final nextLine = i < lines.length - 1 ? lines[i + 1] : null;
        if (nextLine == null) {
          // 最后一行
          buffer.write(line);
        } else if (nextLine.trimLeft().startsWith('```')) {
          // 下一行是代码块开始，不加硬换行
          buffer.write(line);
          buffer.write('\n');
        } else if (nextLine.isEmpty) {
          // 下一个是空行 = 段落分隔，保持原样
          buffer.write(line);
          buffer.write('\n');
        } else if (line.isEmpty) {
          // 当前是空行，保持原样
          buffer.write('\n');
        } else if (line.trimLeft().startsWith('- ') ||
            line.trimLeft().startsWith('* ') ||
            line.trimLeft().startsWith('> ') ||
            line.trimLeft().startsWith('#') ||
            line.trimLeft().startsWith('1. ') ||
            line.trimLeft().startsWith('2. ') ||
            line.trimLeft().startsWith('3. ') ||
            line.trimLeft().startsWith('4. ') ||
            line.trimLeft().startsWith('5. ') ||
            line.trimLeft().startsWith('6. ') ||
            line.trimLeft().startsWith('7. ') ||
            line.trimLeft().startsWith('8. ') ||
            line.trimLeft().startsWith('9. ')) {
          // Markdown 列表/标题/引用项，保持原样
          buffer.write(line);
          buffer.write('\n');
        } else {
          // 普通文本行 → 加硬换行（两个空格+换行）
          buffer.write(line);
          buffer.write('  \n');
        }
      }
    }

    return buffer.toString();
  }

  // ==================== 消息气泡 ====================
  /// 引擎正在执行命令/工具的阶段。
  ///
  /// phase 由 CommandRunner.phaseForCommand / 引擎常量直接给出中文原值
  /// （不经过 UiText.t），所以这里按原值匹配是稳定的。
  static bool _isEngineExecutePhase(String? phase) =>
      phase == '执行命令' || phase == '执行工具' || phase == '检查环境' || phase == '执行变更';

  /// 复制文本的缓存入口：同一份 events/正文只格式化一次。
  String _answerCopyFor(
      List<AgentEvent> events, String content, String streamingContent) {
    final key = (events, '$content\u0000$streamingContent');
    final cached = _answerCopyCache[key];
    if (cached != null) return cached;
    final text = formatAnswerForCopy(
      events: events,
      content: content,
      streamingContent: streamingContent,
    );
    if (_answerCopyCache.length >= 64) {
      _answerCopyCache.clear();
    }
    _answerCopyCache[key] = text;
    return text;
  }

  Widget _buildMessageBubble({
    Key? key,
    required String role,
    required String content,
    required bool isLoading,
    tp.TerminalTab? tab,
    bool showAutoExecute = false,
    bool isAgentRunning = false,
    bool isAgentExecuting = false,
    bool isWaitingChoice = false,
    List<String> pendingOptions = const [],
    List<AgentEvent> events = const [],
    String streamingContent = '',
    String liveReasoning = '',
    String? turnGoal,
    String? enginePendingConfirm,
    ChangePlan? pendingChangePlan,
    bool isLastTurn = false,
  }) {
    final isUser = role == 'user';
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final ui = AgentUiText.of(context);
    // 流式没收尾时正文还会变，复制半截回答不如不复制
    final copyText = isUser || isLoading
        ? ''
        : _answerCopyFor(events, content, streamingContent);

    return Align(
      key: key,
      alignment: Alignment.centerLeft,
      child: Container(
        // 用户提问和 AI 回答同一列宽（满宽）：原来用户消息缩在右侧 85% 宽的
        // 气泡里，一轮对话的左边缘跟着跳，滚动时像两套不同的版式。
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 8),
        padding: isUser
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
            : EdgeInsets.zero,
        decoration: isUser
            ? BoxDecoration(
                gradient: tc.userBubbleGradient,
                borderRadius: const BorderRadius.all(Radius.circular(rMedium)),
                border: Border.all(color: tc.userBubbleBorder, width: 0.8),
              )
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 角色标签（设计稿 .role）：纯文字 11px 品牌色，不再套胶囊底——
            // 每条消息一个描边胶囊会把消息流切成一串标签串。
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  // 设计稿 .role：对话里的助手署名统一叫 Agent，面板头才叫「AI 助手」。
                  isUser ? l10n.terminalRoleYou : 'Agent',
                  style: TextStyle(
                    fontSize: fMicro,
                    color: tc.brand,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (isLoading) ...[
                  const SizedBox(width: 6),
                  SizedBox(
                      width: 9,
                      height: 9,
                      child: CircularProgressIndicator(
                          strokeWidth: 1.5, color: tc.brand)),
                ],
              ],
            ),
            SizedBox(height: isUser ? pXSmall : pSmall),
            // 内容
            // 选区由列表级 SelectionArea 统一管理，这里用普通 Text 才能跨段拖动
            if (isUser)
              CollapsibleMessageText(
                key: ValueKey('user_$content'),
                text: content,
                style: TextStyle(
                  color: tc.textMain,
                  fontSize: fBody,
                  height: 1.5,
                  fontWeight: FontWeight.w500,
                ),
              )
            else ...[
              _buildAIContent(content, tc, tab, showAutoExecute, isLoading,
                  isAgentRunning, isWaitingChoice,
                  pendingOptions: pendingOptions,
                  events: events,
                  streamingContent: streamingContent,
                  liveReasoning: liveReasoning,
                  turnGoal: turnGoal,
                  enginePendingConfirm: enginePendingConfirm,
                  pendingChangePlan: pendingChangePlan,
                  isLastTurn: isLastTurn,
                  isAgentExecuting: isAgentExecuting),
              // 整段复制固定在回答左下角：Markdown 段落、命令卡、输出卡都是独立
              // Text，拖选跨不过去，整段复制只能靠这一个按钮。放在左边缘是因为
              // 右对齐会飘到滚动条旁边，且和结论卡的右端对齐线打架。
              if (copyText.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: pSmall),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _AnswerCopyButton(
                      text: copyText,
                      label: ui.copyAnswer,
                      doneLabel: ui.copied,
                      copiedLabel: ui.answerCopied,
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  /// 取本轮最后一个操作单报告（终态唯一）
  OperationReport? _findOperationReport(List<AgentEvent> events) {
    for (var i = events.length - 1; i >= 0; i--) {
      final event = events[i];
      if (event.isReport && event.operationReport != null) {
        return event.operationReport;
      }
    }
    return null;
  }

  /// 取当前尚未产出结果的命令（运行中用于计划步骤下的"当前命令"）
  String? _findRunningCommand(List<AgentEvent> events) {
    final completed = <String>{};
    for (final event in events) {
      if (event.isResult && event.commandId != null) {
        completed.add(event.commandId!);
      }
    }
    for (var i = events.length - 1; i >= 0; i--) {
      final event = events[i];
      if (event.isCommand && !completed.contains(event.id)) {
        final command = (event.command ?? '').trim();
        if (command.isNotEmpty) return command;
      }
    }
    return null;
  }

  /// 取本轮最新的执行计划（模型每次输出完整计划，最后一个为准）
  List<PlanStep> _findLatestPlan(List<AgentEvent> events) {
    for (var i = events.length - 1; i >= 0; i--) {
      final event = events[i];
      if (event.isPlan &&
          event.planSteps != null &&
          event.planSteps!.isNotEmpty) {
        return event.planSteps!;
      }
    }
    return const [];
  }

  /// 执行一条变更的回滚：远程变更需主机已连接，本机文件还原只需确认
  Future<void> _executeRollback(OperationChange change, String? hostId) async {
    if (_rollbackBusy) return;
    // 台账已不常驻内存缓存：按 id 从库取（await 后检查 mounted 再碰 UI）
    final cached = await ChangeRecordsDao.getById(change.id);
    if (!mounted) return;
    final rollbackCommand = change.rollbackCommand?.trim().isNotEmpty == true
        ? change.rollbackCommand!.trim()
        : (cached?.rollbackCommand?.trim() ?? '');
    // 本机文件还原：把备份/回收区里的副本移回原路径，不经过 executor
    final isLocalRestore =
        change.localRestore || (cached?.isLocalFileRestore ?? false);
    if (!isLocalRestore && rollbackCommand.isEmpty) {
      _showOperationMessage(
          UiText.t(
              '该变更没有可执行的回滚命令', 'This change has no rollback command to run'),
          isError: true);
      return;
    }

    final targetHost =
        (hostId != null && hostId.trim().isNotEmpty) ? hostId.trim() : 'local';
    tp.TerminalTab? targetTab;
    if (!isLocalRestore) {
      for (final tab in ref.read(tp.terminalProvider).tabs) {
        if (tab.hostId == targetHost && tab.isConnected) {
          targetTab = tab;
          break;
        }
      }
      if (targetTab == null) {
        _showOperationMessage(
          UiText.form('主机 {host} 未连接，无法执行回滚', 'Host {host} is not connected; rollback cannot run', {'host': targetHost == 'local' ? UiText.t('本地', 'local') : targetHost}),
          isError: true,
        );
        return;
      }
    }

    final tc = ThemeColors.of(context);
    // targetHost 是 hostId，只有 'local' 这个哨兵值需要翻译；直接翻整串会把
    // IP 也吞进译文。
    final hostLabel =
        targetHost == 'local' ? UiText.t('本地', 'Local') : targetHost;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(UiText.t('确认回滚', 'Confirm rollback')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(L10n.str.ut_2f00778de2(hostLabel),
                  style: TextStyle(color: tc.textMain, fontSize: fSmall)),
              const SizedBox(height: 8),
              Text(
                isLocalRestore
                    ? UiText.t('将把本机文件还原到：', 'Will restore the local file to:')
                    : UiText.t('将执行回滚命令：', 'Will run the rollback command:'),
                style: TextStyle(color: tc.textSub, fontSize: fMicro),
              ),
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: tc.terminalBg,
                  borderRadius: BorderRadius.circular(rXSmall),
                  border: Border.all(color: tc.border),
                ),
                child: SelectableText(
                  isLocalRestore ? change.command : rollbackCommand,
                  style: TextStyle(
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontSize: fMono,
                    color: tc.warn,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                isLocalRestore
                    ? UiText.t('还原会把备份/回收区中的副本放回本机原路径，并写入审计记录。',
                        'Restore puts the backup/trash copy back at its original local path and writes an audit record.')
                    : UiText.t('回滚会修改服务器状态，并写入审计记录。',
                        'Rollback changes server state and writes an audit record.'),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(UiText.t('确认回滚', 'Confirm rollback'),
                style: TextStyle(color: tc.ok)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _rollbackBusy = true);
    try {
      CommandExecutor? executor;
      if (!isLocalRestore) {
        executor =
            targetTab!.isLocal ? targetTab.localService : targetTab.service;
        if (executor == null || !executor.isConnected) {
          _showOperationMessage(
              UiText.t('主机连接已断开，回滚未执行', 'Host disconnected, rollback not run'),
              isError: true);
          return;
        }
      }

      final type =
          ChangeType.values.asNameMap()[change.type] ?? ChangeType.other;
      // 优先用台账里的原始记录：本机还原对（localRestoreFrom/To）只存在于此
      final record = cached ??
          ChangeRecord(
            id: change.id,
            hostId: targetHost,
            command: change.command,
            type: type,
            rollbackCommand: rollbackCommand,
            timestamp: DateTime.now(),
            success: true,
          );
      final result =
          await ChangeRecordService.executeRollback(record, executor);
      if (!mounted) return;
      if (result == null) {
        _showOperationMessage(
            UiText.t('回滚未执行：主机未连接或没有回滚命令',
                'Rollback not run: host not connected or no rollback command'),
            isError: true);
      } else if (result.success) {
        setState(() => _rolledBackChangeIds.add(change.id));
        _showOperationMessage(L10n.str
            .ut_35b3e86940(isLocalRestore ? result.stdout : rollbackCommand));
      } else {
        final reason = result.stderr.trim().isNotEmpty
            ? result.stderr.trim()
            : L10n.str.ut_21823fef80(result.exitCode);
        _showOperationMessage(L10n.str.ut_34ec0a3e03(reason), isError: true);
      }
    } catch (e) {
      if (mounted)
        _showOperationMessage(L10n.str.ut_be42c8efee(e), isError: true);
    } finally {
      if (mounted) setState(() => _rollbackBusy = false);
    }
  }

  /// WP2: 整体回滚一次任务的全部变更（逆序）
  ///
  /// 与单条变更回滚共用 _rollbackBusy 互斥：同一时间只允许一个回滚在跑，
  /// 避免两条回滚链同时改同一份文件。
  Future<void> _executeTaskRollback(OperationReport report) async {
    if (_rollbackBusy) return;
    final taskId = report.taskId;
    final checkpointId = report.checkpointId;
    if (taskId == null ||
        taskId.isEmpty ||
        checkpointId == null ||
        checkpointId.isEmpty) {
      return;
    }
    final cached = TaskCheckpointsDao.getCachedById(checkpointId) ??
        await TaskCheckpointsDao.getById(checkpointId);
    if (cached == null) {
      _showOperationMessage(
          UiText.t('任务快照已过期或不存在', 'Task checkpoint expired or missing'),
          isError: true);
      return;
    }
    if (cached.status == CheckpointStatus.rolledBack) {
      setState(() => _rolledBackTaskIds.add(cached.id));
      _showOperationMessage(
          UiText.t('该任务已回滚', 'This task was already rolled back'));
      return;
    }
    final entries = await TaskCheckpointsDao.getEntries(cached.id);
    if (entries.isEmpty) {
      _showOperationMessage(
          UiText.t('该任务没有可回滚的变更', 'This task has no rollback entries'),
          isError: true);
      return;
    }
    if (!mounted) return;

    final targetHost =
        (report.hostId != null && report.hostId!.trim().isNotEmpty)
            ? report.hostId!.trim()
            : cached.hostId;
    final isLocal = targetHost == 'local';
    tp.TerminalTab? targetTab;
    if (!isLocal) {
      for (final tab in ref.read(tp.terminalProvider).tabs) {
        if (tab.hostId == targetHost && tab.isConnected) {
          targetTab = tab;
          break;
        }
      }
      if (targetTab == null) {
        _showOperationMessage(
          UiText.form('主机 {host} 未连接，无法执行回滚', 'Host {host} is not connected; rollback cannot run', {'host': targetHost}),
          isError: true,
        );
        return;
      }
    }

    final tc = ThemeColors.of(context);
    final preview = entries.reversed.take(12).toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(UiText.t('确认回滚整个任务', 'Confirm task rollback')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                UiText.form('将按变更的逆序回滚 {count} 项，任一步失败即停止：', 'Rolling back {count} items in reverse order; stops on first failure:', {'count': entries.length}),
                style: TextStyle(color: tc.textMain, fontSize: fSmall),
              ),
              const SizedBox(height: 8),
              for (final e in preview)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        e.kind == CheckpointEntryKind.file
                            ? Icons.description_outlined
                            : e.kind == CheckpointEntryKind.service
                                ? Icons.settings_outlined
                                : e.kind == CheckpointEntryKind.package
                                    ? Icons.archive_outlined
                                    : Icons.terminal,
                        size: 12,
                        color: tc.textSub,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          e.target,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: e.isRestorable ? tc.textBody : tc.warn,
                            fontSize: fMicro,
                            fontFamily: kMonoFontFamily,
                            fontFamilyFallback: kMonoFontFallback,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (entries.length > preview.length)
                Text(
                  UiText.form('… 其余 {count} 项', '… and {count} more', {'count': entries.length - preview.length}),
                  style: TextStyle(color: tc.textMuted, fontSize: fMicro),
                ),
              const SizedBox(height: 8),
              Text(
                UiText.t(
                    '回滚会修改目标环境并写入审计记录；标记为黄色的项没有自动回滚依据。',
                    'Rollback changes the target environment and writes an audit record; amber items have no automatic rollback evidence.'),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(UiText.t('确认回滚', 'Confirm rollback'),
                style: TextStyle(color: tc.ok)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _rollbackBusy = true);
    try {
      CommandExecutor? executor;
      if (isLocal) {
        final activeTab = ref.read(tp.terminalProvider).activeTab;
        if (activeTab != null) {
          executor = activeTab.isLocal
              ? activeTab.localService
              : activeTab.service;
        }
      } else {
        executor = targetTab!.isLocal ? targetTab.localService : targetTab.service;
        if (executor == null || !executor.isConnected) {
          _showOperationMessage(
              UiText.t('主机连接已断开，回滚未执行', 'Host disconnected, rollback not run'),
              isError: true);
          return;
        }
      }

      final rollbackReport = await CheckpointService().rollback(
        taskId,
        executor: executor,
        isLocal: isLocal,
      );
      if (!mounted) return;
      if (rollbackReport.fullyRestored) {
        setState(() => _rolledBackTaskIds.add(cached.id));
      }
      await _showTaskRollbackReport(rollbackReport);
    } catch (e) {
      if (mounted) {
        _showOperationMessage('回滚异常：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _rollbackBusy = false);
    }
  }

  /// 展示任务级回滚的逐项结果（失败/跳过必须红色可见，不能谎报成功）
  Future<void> _showTaskRollbackReport(TaskRollbackReport report) async {
    if (!mounted) return;
    final tc = ThemeColors.of(context);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(
          report.fullyRestored
              ? UiText.t('任务已完全回滚', 'Task fully rolled back')
              : UiText.t('回滚完成（有未恢复项）', 'Rollback finished with unresolved items'),
        ),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  UiText.form('成功 {ok} · 失败 {failed} · 跳过 {skipped}', 'Succeeded {ok} · Failed {failed} · Skipped {skipped}', {'ok': report.successCount, 'failed': report.failureCount, 'skipped': report.skippedCount}),
                  style: TextStyle(
                      color: report.hasFailure ? tc.warn : tc.ok,
                      fontSize: fSmall,
                      fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                for (final item in report.items)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          item.skipped
                              ? Icons.remove_circle_outline
                              : item.success
                                  ? Icons.check_circle_outline
                                  : Icons.error_outline,
                          size: 13,
                          color: item.skipped
                              ? tc.warn
                              : item.success
                                  ? tc.ok
                                  : tc.error,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.target,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: tc.textBody,
                                  fontSize: fMicro,
                                  fontFamily: kMonoFontFamily,
                                  fontFamilyFallback: kMonoFontFallback,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                item.message,
                                style: TextStyle(
                                    color: tc.textSub, fontSize: fMicro),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                if (!report.fullyRestored)
                  Text(
                    UiText.t('未恢复项需要人工处理，系统不会把它们标记为已回滚。',
                        'Unresolved items require manual handling and are not marked as rolled back.'),
                    style: TextStyle(color: tc.warn, fontSize: fMicro),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(UiText.t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  /// 断线失败一键重连当前主机
  Future<void> _reconnectHost(AgentEvent event) async {
    final targetHost = (event.hostId != null && event.hostId!.trim().isNotEmpty)
        ? event.hostId!.trim()
        : 'local';
    final activeTab = ref.read(tp.terminalProvider).activeTab;
    if (activeTab == null || activeTab.hostId != targetHost) {
      _showOperationMessage(
          UiText.t('请先切换到该主机再重连', 'Switch to that host before reconnecting'),
          isError: true);
      return;
    }
    if (activeTab.isLocal) {
      _showOperationMessage(
          UiText.t('本地终端不需要重连，请检查终端进程',
              'The local terminal does not reconnect; check the terminal process'),
          isError: true);
      return;
    }
    final config = HostsDao.getCachedById(targetHost);
    if (config == null) {
      _showOperationMessage(
          UiText.t('找不到主机配置，无法重连', 'Host config missing, cannot reconnect'),
          isError: true);
      return;
    }

    _showOperationMessage(L10n.str.ut_99956a3c17(activeTab.title));
    if (mounted) {
      setState(() => _reconnectingHostLabel = activeTab.title);
    }
    try {
      final term = _tabTerminals[activeTab.id];
      final tab = await ref
          .read(tp.terminalProvider.notifier)
          .reconnect(activeTab.id, config,
              columns: term?.viewWidth, rows: term?.viewHeight);
      if (!mounted) return;
      if (tab == null || !tab.isConnected) {
        _showOperationMessage(
            UiText.t('重连失败，请检查网络或密码',
                'Reconnect failed — check the network or password'),
            isError: true);
        return;
      }
      final executor = tab.isLocal ? tab.localService : tab.service;
      ref
          .read(agentProvider.notifier)
          .setExecutor(executor, hostId: tab.hostId, tabId: tab.id);
      _showOperationMessage(UiText.t('重连成功', 'Reconnected'));
    } catch (e) {
      if (mounted)
        _showOperationMessage(L10n.str.ut_c1dbbf6a2c(e), isError: true);
    } finally {
      if (mounted) {
        setState(() => _reconnectingHostLabel = null);
      }
    }
  }

  /// 中断/失败后继续：带上次目标和执行清单开启新一轮，要求先核对状态
  Future<void> _continueOperation(OperationReport report) {
    final reason = report.isCancelled
        ? '用户取消'
        : report.isInterrupted
            ? '达到步数上限'
            : '执行失败';
    return _startContinuation(
      goal: report.goal,
      plan: report.plan,
      reason: reason,
      hostId: report.hostId,
    );
  }

  Future<void> _continueInterruptedTurn({
    String? goal,
    required List<PlanStep> plan,
    String? hostId,
  }) {
    return _startContinuation(
      goal: goal ?? '',
      plan: plan,
      reason: '应用退出或连接中断',
      hostId: hostId,
    );
  }

  Future<void> _startContinuation({
    required String goal,
    required List<PlanStep> plan,
    required String reason,
    String? hostId,
  }) async {
    if (ref.read(agentProvider).isRunning) {
      _showOperationMessage(
          UiText.t(
              'Agent 正在执行，请稍后再试', 'The agent is running — try again shortly'),
          isError: true);
      return;
    }
    if (!_checkAIModelConfigured()) {
      _showAIModelNotConfiguredHint();
      return;
    }
    final activeTab = ref.read(tp.terminalProvider).activeTab;
    if (activeTab == null) {
      _showOperationMessage(
          UiText.t('请先连接主机再继续任务', 'Connect to the host before continuing'),
          isError: true);
      return;
    }
    final targetHost = (hostId != null && hostId.trim().isNotEmpty)
        ? hostId.trim()
        : activeTab.hostId;
    if (activeTab.hostId != targetHost) {
      _showOperationMessage(
          UiText.t('请先切换到该主机再继续任务', 'Switch to that host before continuing'),
          isError: true);
      return;
    }
    final executor =
        activeTab.isLocal ? activeTab.localService : activeTab.service;
    if (!activeTab.isConnected || executor == null || !executor.isConnected) {
      _showOperationMessage(
          UiText.t('请先连接主机再继续任务', 'Connect to the host before continuing'),
          isError: true);
      return;
    }

    final planBlock = plan.isEmpty
        ? ''
        : '\n上次执行清单：\n'
            '${plan.map((s) => '- [${_planStatusMarker(s.status)}] ${s.title}').join('\n')}\n';
    final goalText = goal.trim().isEmpty ? '上一步任务' : goal.trim();
    final prompt = '继续完成之前的目标：$goalText\n$planBlock'
        '上次任务因$reason中断。请先检查当前服务器状态，避免重复已完成或已生效的操作，然后从中断处继续。';
    _autoScrollChat = true;
    ref
        .read(agentProvider.notifier)
        .setExecutor(executor, hostId: activeTab.hostId, tabId: activeTab.id);
    await ref.read(agentProvider.notifier).startTask(prompt);
  }

  String _planStatusMarker(PlanStepStatus status) {
    switch (status) {
      case PlanStepStatus.completed:
        return 'x';
      case PlanStepStatus.inProgress:
        return '>';
      case PlanStepStatus.failed:
        return '!';
      case PlanStepStatus.skipped:
        return '-';
      case PlanStepStatus.pending:
        return ' ';
    }
  }

  /// 多主机矩阵：只重试失败主机
  Future<void> _retryFailedHosts(List<String> failedHostIds) async {
    final hosts = failedHostIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    if (hosts.isEmpty) return;
    if (ref.read(agentProvider).isRunning) {
      _showOperationMessage(
          UiText.t(
              'Agent 正在执行，请稍后再试', 'The agent is running — try again shortly'),
          isError: true);
      return;
    }
    if (!_checkAIModelConfigured()) {
      _showAIModelNotConfiguredHint();
      return;
    }

    final activeTab = ref.read(tp.terminalProvider).activeTab;
    final executor = activeTab?.isLocal == true
        ? activeTab?.localService
        : activeTab?.service;
    if (activeTab == null ||
        !activeTab.isConnected ||
        executor == null ||
        !executor.isConnected) {
      _showOperationMessage('请先连接一台主机再重试', isError: true);
      return;
    }

    final prompt = '上一步批量执行在以下主机失败：${hosts.join(', ')}。'
        '请先分析各主机的失败原因，修复后只重试这些主机；'
        '如果某台主机已断开，请先提示我重连；如果需要多机编排，请提示我开启编排模式。';
    _autoScrollChat = true;
    ref
        .read(agentProvider.notifier)
        .setExecutor(executor, hostId: activeTab.hostId, tabId: activeTab.id);
    await ref.read(agentProvider.notifier).startTask(prompt);
  }

  /// 失败命令重试：把失败上下文带回新一轮 Agent 任务
  Future<void> _retryFailedCommand(AgentEvent event) async {
    final command = (event.command ?? '').trim();
    if (command.isEmpty) return;
    if (ref.read(agentProvider).isRunning) {
      _showOperationMessage(
          UiText.t(
              'Agent 正在执行，请稍后再试', 'The agent is running — try again shortly'),
          isError: true);
      return;
    }
    if (!_checkAIModelConfigured()) {
      _showAIModelNotConfiguredHint();
      return;
    }

    final targetHost = (event.hostId != null && event.hostId!.trim().isNotEmpty)
        ? event.hostId!.trim()
        : 'local';
    final activeTab = ref.read(tp.terminalProvider).activeTab;
    if (activeTab == null ||
        activeTab.hostId != targetHost ||
        !activeTab.isConnected) {
      _showOperationMessage(
          UiText.t(
              '请先切换/重连到该主机再重试', 'Switch to or reconnect that host, then retry'),
          isError: true);
      return;
    }
    final executor =
        activeTab.isLocal ? activeTab.localService : activeTab.service;
    if (executor == null || !executor.isConnected) {
      _showOperationMessage(
          UiText.t('主机连接已断开，请先重连', 'Host disconnected — reconnect first'),
          isError: true);
      return;
    }

    final errorLine = (event.error ?? '').trim().split('\n').first.trim();
    final reason = errorLine.isNotEmpty ? '：$errorLine' : '';
    final prompt = '上一步命令 `$command` 执行失败$reason。'
        '请先分析失败原因，修复后重试；如果需要我确认或重连，请明确告诉我。';
    _autoScrollChat = true;
    ref
        .read(agentProvider.notifier)
        .setExecutor(executor, hostId: activeTab.hostId, tabId: activeTab.id);
    await ref.read(agentProvider.notifier).startTask(prompt);
  }

  void _showOperationMessage(String message, {bool isError = false}) {
    if (!mounted) return;
    clearTopToast();
    showTopSnackBar(
        context,
        SnackBar(
          content: Text(message, style: const TextStyle(fontSize: fSmall)),
          duration: Duration(seconds: isError ? 4 : 2),
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.all(16),
          backgroundColor: isError
              ? ThemeColors.of(context).error.withValues(alpha: 0.95)
              : null,
        ));
  }

  /// AI 回复内容渲染：优先用结构化事件列表渲染卡片，fallback 到旧的纯文本/ReAct 解析
  /// 目标是否就是上一条用户消息本身。
  ///
  /// 会话里 report.goal 通常直接取自用户输入，结果层再复述一遍，屏幕上就是
  /// 两段一模一样的大字。只在两者确实重合时省略，独立场景仍保留目标。
  bool _goalEchoesPrompt(String goal, String? prompt) {
    if (prompt == null) return false;
    String norm(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
    final g = norm(goal);
    final p = norm(prompt);
    if (g.length < 12 || p.length < 12) return false;
    return g == p || p.contains(g) || g.contains(p);
  }

  /// raw fallback 的事件缓存：_buildAIContent 在 build 期跑，每帧重新 parse
  /// 整段正文是白费；老会话消息渲染后正文不变，按内容字符串缓存上次解析结果。
  String? _rawFallbackCacheKey;
  List<AgentEvent> _rawFallbackCacheEvents = const [];

  List<AgentEvent> _rawFallbackEventsFor(String text) {
    if (text == _rawFallbackCacheKey) return _rawFallbackCacheEvents;
    final events = parseRawReactFallbackEvents(text);
    _rawFallbackCacheKey = text;
    _rawFallbackCacheEvents = events;
    return events;
  }

  /// 去掉"其实是正文草稿"的思考行。
  ///
  /// 模型有时把最终回答整段写进推理里，于是同一段 Markdown 先以三行原始
  /// 文本出现在思考行，再被正文渲染一遍——两边都是几百字，屏幕上就是重复。
  /// 只在思考**包含**完整一段正文时丢弃，正常推理不受影响。
  List<AgentEvent> _dedupeProcessEvents(List<AgentEvent> events) {
    final cached = _dedupeCache[events];
    if (cached != null) return cached;
    String norm(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
    final texts = events
        .where((e) => e.isText)
        .map((e) => norm(e.text ?? ''))
        .where((t) => t.length >= 120)
        .toList(growable: false);
    if (texts.isEmpty) {
      if (_dedupeCache.length >= 64) _dedupeCache.clear();
      _dedupeCache[events] = events;
      return events;
    }
    bool isDraft(AgentEvent e) {
      if (!e.isThought) return false;
      final t = norm(e.text ?? '');
      if (t.length < 120) return false;
      return texts.any(t.contains);
    }

    final result = events.where((e) => !isDraft(e)).toList(growable: false);
    if (_dedupeCache.length >= 64) {
      _dedupeCache.clear();
    }
    _dedupeCache[events] = result;
    return result;
  }

  /// 两段文字是否只是标题符号/空白差异（正文与结论重复时只留一份）
  bool _sameAnswerText(String a, String b) {
    String n(String s) => s
        .replaceAll(RegExp(r'^#{1,6}\s*', multiLine: true), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return n(a) == n(b);
  }

  Widget _buildAIContent(
    String content,
    ThemeColors tc,
    tp.TerminalTab? tab,
    bool showAutoExecute,
    bool isLoading,
    bool isAgentRunning,
    bool isWaitingChoice, {
    List<String> pendingOptions = const [],
    List<AgentEvent> events = const [],
    String streamingContent = '',
    String liveReasoning = '',
    String? turnGoal,
    String? enginePendingConfirm,
    ChangePlan? pendingChangePlan,
    bool isLastTurn = false,
    bool isAgentExecuting = false,
  }) {
    // 合并两种待确认来源：引擎自动流程（enginePendingConfirm）和手动播放（_pendingConfirmCommand）
    final effectivePendingConfirm = enginePendingConfirm ??
        (tab == null ? _pendingConfirmCommand : _tabPendingConfirm[tab.id]);

    // 判断某命令是否是引擎等待确认的命令（走 confirmCommand/rejectCommand 路径）
    bool isEngineConfirm(String command) =>
        enginePendingConfirm != null && enginePendingConfirm == command.trim();

    // 优先使用结构化事件渲染（ReAct 格式已由 ReActStreamParser 正确解析）
    Widget buildEventContent(List<AgentEvent> source) => AgentEventContent(
          events: source,
          tc: tc,
          tab: tab,
          showAutoExecute: showAutoExecute,
          isLoading: isLoading,
          isWaitingChoice: isWaitingChoice,
          pendingOptions: pendingOptions,
          // 实时推理接到时间线末尾：思考发生在它真实的位置上，
          // 而不是浮在整条回答顶部、结束后又凭空消失
          liveReasoning: liveReasoning,
          agentExecuting: isAgentExecuting,
          executingCommand:
              tab == null ? _executingCommand : _tabExecutingCommand[tab.id],
          pendingConfirmCommand: effectivePendingConfirm,
          pendingChangePlan: pendingChangePlan,
          markdownBuilder: _buildMarkdownText,
          onExecuteCommand: _executeLineDirectly,
          onConfirmCommand: (command) {
            if (isEngineConfirm(command)) {
              // 引擎自动流程：走 confirmCommand 解析 completer
              ref.read(agentProvider.notifier).confirmCommand();
            } else {
              // 手动播放流程：直接在终端执行
              final activeTab = ref.read(tp.terminalProvider).activeTab;
              if (activeTab != null)
                _executeLineDirectly(command, true, activeTab);
            }
          },
          onRejectCommand: () {
            if (enginePendingConfirm != null) {
              ref.read(agentProvider.notifier).rejectCommand();
            } else {
              setState(() => _pendingConfirmCommand = null);
            }
          },
          onSelectChoice: _onOptionSelected,
          onRetryFailedCommand: _retryFailedCommand,
          onReconnectHost: _reconnectHost,
          onRetryFailedHosts: _retryFailedHosts,
        );

    // 有操作单报告：按发生顺序铺开过程，再收结论、复制、执行清单。
    //
    // 之前是「结论 → 计划 → 正文 → 过程折叠」：用户先看到结论，真正的
    // 思考 / 命令 / 输出被压到最后一次点击里，顺序和实际发生顺序相反。
    final report = _findOperationReport(events);
    if (events.isNotEmpty) {
      // D1 raw fallback（events 非空但无正文事件、非加载中）：正文是原始 ReAct
      // 协议文本时解析成事件复用同一条渲染路径，协议行不再当正文显示。
      final hasAIContentEvents = events.any((e) =>
          e.isThought || e.isCommand || e.isText || e.isAsk || e.isFinish);
      final rawFallbackText = (!hasAIContentEvents && !isLoading)
          ? (streamingContent.trim().isNotEmpty ? streamingContent : content)
          : null;
      List<AgentEvent> rawFallbackEvents = const [];
      if (rawFallbackText != null) {
        final parsed = _rawFallbackEventsFor(rawFallbackText);
        // 只认正文可见事件（思考/命令/正文/询问/完成）；plan-only 在
        // 事件流渲染里不产出内容，必须继续走原文兜底，否则正文变空。
        if (hasVisibleReactEvents(parsed)) {
          rawFallbackEvents = _dedupeProcessEvents(parsed);
        }
      }
      if (report != null) {
        final processEvents = _dedupeProcessEvents(events
            .where((e) => !e.isReport && !e.isFinish && !e.isPlan)
            .toList(growable: false));
        final planSteps =
            report.plan.isNotEmpty ? report.plan : _findLatestPlan(events);
        // 回答正文只留一份：正文缺失时用"结论"兜底，正文与结论同义时也只渲染
        // 一次。结论卡里的那一段不再单独展示——同一句话在大字标题下再讲一遍，
        // 是整条回答最明显的重复。
        final body = (report.answerBody ?? '').trim();
        final conclusion = report.conclusion.trim();
        final answerText = body.isNotEmpty && !_sameAnswerText(body, conclusion)
            ? body
            : conclusion;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. 过程：思考 / 命令 / 输出按原始顺序交错
            if (processEvents.isNotEmpty) buildEventContent(processEvents),
            // 2. 回答正文：和过程里的命令行同一套框（透明填充 + 1px 边框 +
            //    10px 圆角），左右不再内缩——原来无边框的正文比上下卡片更宽，
            //    读起来像另一套版式。
            if (answerText.isNotEmpty) _answerCard(answerText, tc),
            // 3. 结果层：状态 / 主机 / 耗时 / 变更数 / 下一步
            Padding(
              padding: const EdgeInsets.only(top: pModule),
              child: OperationSheet(
                report: report,
                tc: tc,
                markdownBuilder: _buildMarkdownText,
                // 目标就是上一条用户消息时不再复述
                showGoal: !_goalEchoesPrompt(report.goal, turnGoal),
                // 过程已经在上面按顺序铺开，这里不留「过程与证据」折叠
                hasEvidence: false,
                showEvidence: false,
                evidenceBuilder: () => const SizedBox.shrink(),
                // 正文与结论合并到上面那块，结果卡只留结果
                showAnswerBody: false,
                showConclusion: false,
                // 执行清单移到整条回答的最底部
                showPlan: false,
                plan: const [],
                rolledBackChangeIds: _rolledBackChangeIds,
                rolledBackTaskIds: _rolledBackTaskIds,
                onRollbackChange: _executeRollback,
                onRollbackCheckpoint: _executeTaskRollback,
                rollbackBusy: _rollbackBusy,
                onOpenAudit: () {
                  final host = report.hostId;
                  final query = (host != null && host.isNotEmpty)
                      ? '?hostId=${Uri.encodeComponent(host)}'
                      : '';
                  context.push('/audit-log$query');
                },
                onContinueOperation: () => _continueOperation(report),
              ),
            ),
            // 4. 执行清单：整条回答的最后一块（运行中由贴底清单承担）
            if (planSteps.isNotEmpty && !_planPinnedActive) ...[
              const SizedBox(height: pModule),
              PlanPanel(
                steps: planSteps,
                tc: tc,
                initiallyExpanded: isLastTurn ? null : false,
                // 只有"最后一轮 + 任务真在跑"才呼吸：历史回合里的 inProgress
                // 是残留状态，让它闪下去会把整个 App 钉在刷新率上。
                pulseInProgress: isAgentRunning && isLastTurn,
                margin: EdgeInsets.zero,
              ),
            ],
          ],
        );
      }

      // 旧会话/进行中：保持原有事件流渲染
      final plan = _findLatestPlan(events);
      final interrupted = !isAgentRunning &&
          !isLoading &&
          !isWaitingChoice &&
          isInterruptedTurn(events);
      final runningCommand =
          isAgentRunning ? _findRunningCommand(events) : null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 历史中断回合：明确标记并允许继续
          if (interrupted)
            InterruptedTurnBanner(
              tc: tc,
              goal: turnGoal,
              // E-3：中断原因是"确认超时"时要说明白，否则用户会误以为是
              // 自己点了取消或系统出错；继续入口本身已经在这里了。
              reason: hasConfirmTimeoutNotice(events)
                  ? UiText.t('等待你确认超时（10 分钟），已自动取消 —— 可重新发起',
                      'Timed out waiting for your confirmation (10 min) and was auto-cancelled — you can start it again')
                  : null,
              onContinue: () => _continueInterruptedTurn(
                goal: turnGoal,
                plan: plan,
                hostId: lastEventHostId(events),
              ),
            ),
          // 过程一条不折：用户要的是"AI 输出什么就看到什么"
          // 实时推理（reasoning_content）已经作为时间线末尾的思考行渲染，
          // 不再单独浮一个「模型思考」块——它停在回答顶部、每步结束又被清空，
          // 看上去就像"思考凭空消失"。也不再有「思考中」块：它装的是流式正文
          // （模型写的说明/答案），不是思考。
          buildEventContent(_dedupeProcessEvents(events)),
          // 没有 AI 内容事件时（流式早期或纯文本兜底）显示正文：
          // 正文是原始 ReAct 协议文本（老会话）时走结构化渲染，协议行不当正文；
          // 非协议正文（普通 Markdown，含代码示例）不解析、原样渲染 ——
          // 解析器会把任意围栏变成带执行按钮的命令卡，不能对普通回答动刀。
          if (rawFallbackEvents.isNotEmpty)
            buildEventContent(rawFallbackEvents)
          else if (rawFallbackText != null)
            _answerCard(rawFallbackText, tc),
          // 执行清单固定在这条回答的最底部；运行中则由贴底清单承担，
          // 这里抑制，避免同一份计划同屏出现两次。
          if (plan.isNotEmpty && !_planPinnedActive) ...[
            const SizedBox(height: pModule),
            PlanPanel(
              steps: plan,
              tc: tc,
              currentCommand: runningCommand,
              // 历史回合默认收起，只留"进度 + 当前步"一行
              initiallyExpanded: isLastTurn ? null : false,
              // 同上：历史回合的进行中步骤不呼吸
              pulseInProgress: isAgentRunning && isLastTurn,
              margin: EdgeInsets.zero,
            ),
          ],
        ],
      );
    }

    // 非 Agent 模式：纯 Markdown + 代码块渲染
    final segments = _splitContentByCodeBlocks(content);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ...segments.map((seg) {
          if (seg.isCodeBlock) {
            final lang = seg.language;
            final isShell = lang == 'bash' ||
                lang == 'sh' ||
                lang == 'shell' ||
                lang == 'zsh';
            if (isShell) {
              return buildCodeBlockWithExecuteButton(
                seg.content,
                tc,
                tab,
                showAutoExecute,
                isLoading,
                executingCommand: tab == null
                    ? _executingCommand
                    : _tabExecutingCommand[tab.id],
                pendingConfirmCommand: effectivePendingConfirm,
                onExecute: _executeLineDirectly,
                onConfirm: (command) {
                  if (isEngineConfirm(command)) {
                    ref.read(agentProvider.notifier).confirmCommand();
                  } else {
                    final activeTab = ref.read(tp.terminalProvider).activeTab;
                    if (activeTab != null)
                      _executeLineDirectly(command, true, activeTab);
                  }
                },
                onReject: () {
                  if (enginePendingConfirm != null) {
                    ref.read(agentProvider.notifier).rejectCommand();
                  } else {
                    setState(() => _pendingConfirmCommand = null);
                  }
                },
              );
            } else {
              return buildPlainCodeBlock(seg.content, tc);
            }
          } else {
            if (seg.content.trim().isEmpty) return const SizedBox.shrink();
            return _buildMarkdownText(seg.content, tc);
          }
        }),
        if (isWaitingChoice && pendingOptions.isNotEmpty)
          buildOptionButtons(pendingOptions, tc, false,
              onSelectChoice: _onOptionSelected),
      ],
    );
  }

  /// 回答正文的容器：与命令行 / 结果卡同一套（见 [agentAnswerCard]）
  Widget _answerCard(String text, ThemeColors tc) =>
      agentAnswerCard(_buildMarkdownText(text, tc), tc);

  /// 渲染一段 Markdown 文本（用于 thought/text/info 的自动追加显示）。
  ///
  /// 围栏代码块先拆出来单独渲染：flutter_markdown 的 `code` 样式同时作用于行内
  /// 代码和整块代码的正文，想给行内代码上字色就会把整块也染上；块走独立容器，
  /// 行内代码才敢直接用字色区分，而不是在字后面垫一块深色补丁。
  Widget _buildMarkdownText(String text, ThemeColors tc,
      {bool streaming = false}) {
    // 流式增量渲染：稳定前缀走缓存块，只有正在增长的尾部重新解析
    if (streaming && text.length > 1024) {
      final incremental = _buildStreamingMarkdown(text, tc);
      if (incremental != null) return incremental;
    }
    final bodies = <Widget>[];
    for (final seg in _splitContentByCodeBlocks(text)) {
      if (seg.isCodeBlock) {
        bodies.add(buildPlainCodeBlock(seg.content, tc));
        continue;
      }
      if (seg.content.trim().isEmpty) continue;
      // 表格先切出来单独渲染：flutter_markdown 0.6.x 的 builders 对块级元素
      // 不生效，表格始终均分列宽；这里按内容自适应宽度渲染。
      for (final chunk in _splitMarkdownTablesCached(seg.content)) {
        final table = chunk.table;
        if (table != null) {
          bodies.add(SmartMarkdownTable(data: table, tc: tc));
        } else if (chunk.text.trim().isNotEmpty) {
          bodies.add(_CachedMarkdownText(
            text: chunk.text,
            isLight: tc.isLight,
            tc: tc,
            builder: (text, theme) => MarkdownBody(
              data: _preprocessMarkdown(text),
              // 交给外层 SelectionArea 统一选择：selectable=true 会让 flutter_markdown
              // 为每个段落生成独立 SelectableText，选区被限制在单段内。
              selectable: false,
              styleSheet: buildAgentMarkdownStyle(theme),
              onTapLink: (text, href, title) {},
            ),
          ));
        }
      }
    }
    if (bodies.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: bodies.length == 1
          ? bodies.single
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: bodies,
            ),
    );
  }

  /// 流式 Markdown 增量分割缓存：稳定前缀只增不改，记录前缀及其分割结果，
  /// 每次 flush 只分割新完成的段落，避免对全文反复全量分割+解析（O(n²)）。
  String _streamMdBase = '';
  List<_ContentSegment> _streamMdSegs = const [];

  /// 流式增量渲染：在代码块外的最后一个段落边界（空行）切成
  ///「稳定前缀 + 活跃尾部」。前缀按代码块/文本段拆成独立缓存块，文本不再
  /// 变化、缓存必命中；只有尾部（正在增长的段落）每次 flush 重解析。
  Widget? _buildStreamingMarkdown(String text, ThemeColors tc) {
    final cut = stableParagraphCut(text);
    if (cut <= 0) return null;
    final head = text.substring(0, cut);
    final tail = text.substring(cut);
    List<_ContentSegment> segs;
    if (head == _streamMdBase) {
      segs = _streamMdSegs;
    } else if (_streamMdBase.isNotEmpty && head.startsWith(_streamMdBase)) {
      // 新旧前缀都结束于代码块外的段落边界，增量可以独立分割后追加
      final delta = head.substring(_streamMdBase.length);
      segs = [..._streamMdSegs, ..._splitContentByCodeBlocksInternal(delta)];
      _streamMdBase = head;
      _streamMdSegs = segs;
    } else {
      segs = _splitContentByCodeBlocksInternal(head);
      _streamMdBase = head;
      _streamMdSegs = segs;
    }
    final children = <Widget>[];
    for (final seg in segs) {
      if (seg.isCodeBlock) {
        children.add(buildPlainCodeBlock(seg.content, tc));
      } else if (seg.content.trim().isNotEmpty) {
        children.add(_buildMarkdownText(seg.content, tc));
      }
    }
    if (tail.trim().isNotEmpty) {
      // 尾部含未闭合代码围栏时：围栏内容直接按纯代码块渲染，
      // 避免增长中的代码块被当 Markdown 全文重解析
      final fence = unclosedFenceSplit(tail);
      if (fence != null) {
        if (fence.$1.trim().isNotEmpty) {
          children.add(_buildMarkdownText(fence.$1, tc));
        }
        children.add(buildPlainCodeBlock(fence.$2, tc));
      } else {
        children.add(_buildMarkdownText(tail, tc));
      }
    }
    if (children.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  /// 将内容按代码块分割（带缓存）
  List<_ContentSegment> _splitContentByCodeBlocks(String content) {
    if (content.length > _maxCachedMarkdownChars) {
      return _splitContentByCodeBlocksInternal(content);
    }
    if (_splitCache.containsKey(content)) {
      return _splitCache[content]!;
    }
    final result = _splitContentByCodeBlocksInternal(content);
    _splitCache[content] = result;
    // 限制缓存大小
    if (_splitCache.length > 100) {
      _splitCache.remove(_splitCache.keys.first);
    }
    return result;
  }

  /// splitMarkdownTables 的缓存版本：历史消息重建时避免全文逐行正则重扫。
  List<MarkdownTableChunk> _splitMarkdownTablesCached(String content) {
    final cached = _tableSplitCache[content];
    if (cached != null) return cached;
    final result = splitMarkdownTables(content);
    if (_tableSplitCache.length > 100) {
      _tableSplitCache.remove(_tableSplitCache.keys.first);
    }
    _tableSplitCache[content] = result;
    return result;
  }

  /// 内部实现：将内容按代码块分割
  List<_ContentSegment> _splitContentByCodeBlocksInternal(String content) {
    final segments = <_ContentSegment>[];
    final regex = RegExp(r'```(\w*)\s*\n([\s\S]*?)```', multiLine: true);
    int lastEnd = 0;
    for (final match in regex.allMatches(content)) {
      // 代码块前的文本
      if (match.start > lastEnd) {
        final before = content.substring(lastEnd, match.start);
        if (before.trim().isNotEmpty) {
          segments.add(_ContentSegment(before, false));
        }
      }
      // 代码块内容和语言标识
      final lang = match.group(1) ?? '';
      final code = match.group(2) ?? '';
      segments.add(_ContentSegment(code, true,
          language: lang.isEmpty ? null : lang.toLowerCase()));
      lastEnd = match.end;
    }
    // 剩余文本
    if (lastEnd < content.length) {
      final remaining = content.substring(lastEnd);
      if (remaining.trim().isNotEmpty) {
        segments.add(_ContentSegment(remaining, false));
      }
    }
    if (segments.isEmpty) {
      segments.add(_ContentSegment(content, false));
    }
    return segments;
  }

  /// 选项按钮点击处理：如果 agent 正在等待选择则回复选择，否则作为新任务发送
  void _onOptionSelected(String option) {
    final agentState = ref.read(agentProvider);
    if (agentState.isWaitingChoice) {
      ref.read(agentProvider.notifier).selectChoice(option);
    } else {
      ref.read(agentProvider.notifier).startTask(option);
    }
  }

  /// 掩码密码输入弹窗 —— Agent 的 provide_password 工具走这里收集特权密码。
  ///
  /// 返回值只在调用栈里流转到 CredentialsStore：不写 provider state、
  /// 不进对话历史、也不落日志（AGENTS.md R7）。
  Future<String?> _requestSecret(String title, String message) {
    if (!mounted) return Future.value(null);
    final tc = ThemeColors.of(context);
    final controller = TextEditingController();
    // 同 _requestInteractiveInput：关闭动画期间 TextField 仍会 build，
    // 立即 dispose 会命中「controller used after being disposed」断言。
    void disposeController() {
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    }

    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        bool obscure = true;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            backgroundColor: tc.cardElevated,
            title: Text(title,
                style: TextStyle(color: tc.textMain, fontSize: fBody)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message,
                    style: TextStyle(
                        color: tc.textSub, fontSize: fSmall, height: 1.5)),
                const SizedBox(height: pCompact),
                TextField(
                  controller: controller,
                  autofocus: true,
                  obscureText: obscure,
                  style: TextStyle(color: tc.textMain, fontSize: fBody),
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: UiText.t('密码', 'Password'),
                    labelStyle: TextStyle(color: tc.textSub, fontSize: fSmall),
                    filled: true,
                    fillColor: tc.card,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: pCompact, vertical: pSmall),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(rInput),
                      borderSide: BorderSide(color: tc.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(rInput),
                      borderSide: BorderSide(color: tc.brand),
                    ),
                    suffixIcon: IconButton(
                      icon: Icon(
                          obscure ? Icons.visibility_off : Icons.visibility,
                          size: 16,
                          color: tc.textSub),
                      tooltip: obscure
                          ? UiText.t('显示', 'Show')
                          : UiText.t('隐藏', 'Hide'),
                      onPressed: () => setDialogState(() => obscure = !obscure),
                    ),
                  ),
                  onSubmitted: (value) => Navigator.of(ctx).pop(value),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(UiText.t('取消', 'Cancel'),
                    style: TextStyle(color: tc.textSub, fontSize: fSmall)),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(controller.text),
                child: Text(UiText.t('确定', 'OK'),
                    style: const TextStyle(fontSize: fSmall)),
              ),
            ],
          ),
        );
      },
    ).whenComplete(disposeController);
  }

  /// 确认类交互提示（yes/no、[Y/n]、Press ENTER 等）的自由文本输入弹窗。
  ///
  /// 与 [_requestSecret] 的区别：不掩码、不进凭据库 —— 答案是普通输入，
  /// 只经引擎写进终端 stdin 与事件时间线，不进对话历史。
  /// 空串 = 直接回车，是合法答案（Press ENTER 类提示）；取消返回 null，
  /// 引擎按 interactivePrompt 中断命令。密码类提示不会到达这里（R7）。
  Future<String?> _requestInteractiveInput(String prompt) {
    if (!mounted) return Future.value(null);
    final tc = ThemeColors.of(context);
    final controller = TextEditingController();
    // 弹窗关闭动画期间 TextField 仍在 build：立即 dispose 会让
    // AnimatedWidget 在 didUpdateWidget 里 addListener 到已销毁的 controller
    // 并抛出 "A TextEditingController was used after being disposed"。
    // 延后到下一帧之后再释放。
    void disposeController() {
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    }

    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(UiText.t('命令等待输入', 'Command awaiting input'),
            style: TextStyle(color: tc.textMain, fontSize: fBody)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(prompt,
                style: TextStyle(
                    color: tc.textSub, fontSize: fSmall, height: 1.5)),
            const SizedBox(height: pCompact),
            TextField(
              controller: controller,
              autofocus: true,
              style: TextStyle(color: tc.textMain, fontSize: fBody),
              decoration: InputDecoration(
                isDense: true,
                labelText:
                    UiText.t('输入（留空 = 直接回车）', 'Input (empty = press Enter)'),
                labelStyle: TextStyle(color: tc.textSub, fontSize: fSmall),
                filled: true,
                fillColor: tc.card,
                contentPadding: const EdgeInsets.symmetric(
                    horizontal: pCompact, vertical: pSmall),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(rInput),
                  borderSide: BorderSide(color: tc.border),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(rInput),
                  borderSide: BorderSide(color: tc.brand),
                ),
              ),
              onSubmitted: (value) => Navigator.of(dialogCtx).pop(value),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: Text(UiText.t('取消', 'Cancel'),
                style: TextStyle(color: tc.textSub, fontSize: fSmall)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogCtx).pop(controller.text),
            child: Text(UiText.t('确定', 'OK'),
                style: const TextStyle(fontSize: fSmall)),
          ),
        ],
      ),
    ).whenComplete(disposeController);
  }

  /// 本机目录权限弹窗。只返回当前任务的一次性确认，不修改长期白名单。
  /// 敏感路径在工具层就被拒绝，不会走到这里。
  Future<bool> _requestLocalDir(
    String path,
    String reason,
    LocalAccessMode mode,
  ) async {
    if (!mounted) return false;
    final ui = AgentUiText.of(context);
    final approved = await showLocalDirAuthDialog(
      context,
      path: path,
      reason: reason,
      mode: mode,
    );
    if (!approved || !mounted) return false;
    // 弹窗期间任务可能已被取消；引擎授权服务还会按代际再次复核。
    if (!ref.read(agentProvider).isRunning) return false;
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(ui.localExecAuthorized(path),
            style: const TextStyle(fontSize: fSmall)),
        duration: const Duration(seconds: 2),
      ),
    );
    return true;
  }

  /// 直接执行命令行
  Future<void> _executeLineDirectly(
      String command, bool dangerous, tp.TerminalTab tab) async {
    // R1+R3: 命令发给传入的 tab，状态也必须记到该 tab 名下。
    // 下方有 800ms await，期间用户可能切 tab；_executingCommand / _executedCommands
    // 这些便捷 getter 是按 _currentTabId 寻址的，await 后会写到新 tab 上。
    // 这里全部改为用捕获的 tab.id 显式寻址，全程绑定命令归属的 tab。
    final tabId = tab.id;

    // 危险命令：首次点击展开内联确认按钮，第二次点击确认才执行
    if (dangerous && _tabPendingConfirm[tabId] != command) {
      setState(() => _tabPendingConfirm[tabId] = command);
      return;
    }
    // 确认执行或安全命令直接执行
    setState(() => _tabPendingConfirm[tabId] = null);

    setState(() => _tabExecutingCommand[tabId] = command);

    // 发送命令到终端
    if (tab.isLocal) {
      tab.localService?.writeToTerminal('$command\n');
    } else {
      tab.service?.writeToTerminal('$command\n');
    }

    await Future.delayed(const Duration(milliseconds: 800));

    if (mounted) {
      setState(() {
        (_tabExecutedCommands[tabId] ??= {}).add(command);
        _tabExecutingCommand[tabId] = null;
      });
    }
  }

  /// 把文本交给 agent。`onSend` 与 `/goal` 首轮共用这段执行器绑定，避免两份实现漂移。
  Future<void> _sendToAgent(String text, {required bool isConnected}) async {
    if (!_checkAIModelConfigured()) {
      _showAIModelNotConfiguredHint();
      return;
    }
    _autoScrollChat = true; // 用户发送新消息时恢复自动滚动
    if (!isConnected) return;
    final tab = ref.read(tp.terminalProvider).activeTab;
    // 本地终端用 localService，SSH 用 service
    final CommandExecutor? executor =
        tab?.isLocal == true ? tab?.localService : tab?.service;
    final notifier = ref.read(agentProvider.notifier);
    notifier.setExecutor(executor,
        hostId: tab?.hostId ?? 'local', tabId: tab?.id);
    // O5: 等待确认/ask 期间 state.isRunning 为 false（输入框显示发送按钮），
    // 但引擎仍在运行：此时发送应走补充指令通道，而不是被 startTask 拒绝
    final agentState = ref.read(agentProvider);
    if (agentState.isRunning ||
        agentState.isWaitingConfirm ||
        agentState.isWaitingChoice) {
      await notifier.steer(text);
      return;
    }
    await notifier.startTask(text);
  }

  /// O5: 运行中补充指令（steering）：不启动新任务，下一轮循环边界注入。
  void _steerToAgent(String text, {required bool isConnected}) {
    if (!isConnected) return;
    _autoScrollChat = true;
    ref.read(agentProvider.notifier).steer(text);
  }

  void _showGoalHint(String message) {
    showTopSnackBar(
        context,
        SnackBar(
          content: Text(message, style: const TextStyle(fontSize: fBody)),
          duration: const Duration(seconds: 3),
        ));
  }

  /// 切换执行权限档位；全自动先弹一次范围警告。
  Future<void> _applyPermissionMode(AgentPermissionMode mode) async {
    if (mode == ref.read(agentProvider).permissionMode) return;
    final ui = AgentUiText.of(context);
    if (mode == AgentPermissionMode.fullAuto) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final tc = ThemeColors.of(ctx);
          return AlertDialog(
            backgroundColor: tc.cardElevated,
            title: Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: tc.error, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    ui.permissionModeFullAutoWarningTitle,
                    style: TextStyle(color: tc.textMain, fontSize: fBody),
                  ),
                ),
              ],
            ),
            content: Text(
              ui.permissionModeFullAutoWarningBody,
              style: TextStyle(
                color: tc.textSub,
                fontSize: fSmall,
                height: 1.5,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(ui.cancel,
                    style: TextStyle(color: tc.textSub, fontSize: fSmall)),
              ),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: tc.error),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(ui.permissionModeEnable,
                    style: const TextStyle(fontSize: fSmall)),
              ),
            ],
          );
        },
      );
      if (ok != true || !mounted) return;
    }
    ref.read(agentProvider.notifier).setPermissionMode(mode);
    if (!mounted) return;
    _showGoalHint(ui.permissionModeSwitched(
      ui.permissionModeLabel(mode),
      ui.permissionModeDescription(mode),
    ));
  }

  /// `/plan`：只要计划、不执行。临时置只读，结束后**恢复原档位而不是恢复询问**——
  /// 本来就在自动/全自动的用户不该被这次操作顺手改档。
  Future<void> _runPlanOnly(String objective,
      {required bool isConnected}) async {
    final notifier = ref.read(agentProvider.notifier);
    // 权限档位必须按 host 读写：计划任务可能跑几百秒，期间用户完全可能切 tab，
    // 那时用"活跃 host"的 toggle 就会改到另一台机器上（AGENTS.md R3）
    final planHostId = ref.read(agentProvider).hostId ?? 'local';
    final wasMode = notifier.permissionModeFor(planHostId);
    final enteredReadOnly = wasMode != AgentPermissionMode.readOnly;
    if (enteredReadOnly) {
      notifier.setPermissionModeForHost(
          planHostId, AgentPermissionMode.readOnly);
    }
    try {
      await _sendToAgent(
        '【只要计划，不要执行】\n目标：$objective\n\n'
        '请只输出执行计划（用 计划: 列出步骤与每步要跑的命令），不要执行任何命令；'
        '本次已临时开启只读模式，任务结束后会恢复你原来的设置。',
        isConnected: isConnected,
      );
    } finally {
      // 重读一次：任务期间用户可能自己动过这个档位，只在他没动时还原。
      // 页面已销毁时不还原——那种情况下留在只读是安全方向。
      if (mounted) {
        final nowMode = notifier.permissionModeFor(planHostId);
        if (shouldRestorePermissionMode(before: wasMode, now: nowMode)) {
          notifier.setPermissionModeForHost(planHostId, wasMode);
        }
      }
    }
  }

  /// `/model`：切模型。歧义时列候选让用户选，不猜——猜错等于换了一个计费不同的后端。
  bool _handleModelCommand(String? rest) {
    if (_activeAgentBusy) {
      _showGoalHint(AppLocalizations.of(context)!.terminalModelLockedRunning);
      return true;
    }
    final choices =
        AIModelSelectionService.allChoices(ref.read(aiEndpointsProvider));
    if (choices.isEmpty) {
      _showGoalHint(UiText.t('还没有配置模型，请到 设置 → AI 模型 添加',
          'No model configured yet — add one in Settings → AI models'));
      return true;
    }
    String labelOf(AIModelChoice c) {
      final duplicated = choices
              .where((x) =>
                  x.displayName.toLowerCase() == c.displayName.toLowerCase())
              .length >
          1;
      return duplicated ? '${c.displayName}（${c.endpointName}）' : c.displayName;
    }

    final labels = {for (final c in choices) c.modelId: labelOf(c)};
    final wanted = (rest ?? '').trim().toLowerCase();
    if (wanted.isEmpty) {
      final currentLabel = labels[_currentModelConfig?.id] ??
          _currentModelConfig?.name ??
          UiText.t('未选择', 'none');
      final tier = _localizedReasoningLabel(
          _currentModelConfig?.reasoningLabel, AppLocalizations.of(context)!);
      _showGoalHint('当前：$currentLabel${tier == null ? '' : ' · $tier'}\n'
          '可选：${labels.values.join('、')}\n用法：/model <名称>');
      return true;
    }
    final candidates = matchModelNames(labels.values, wanted);
    if (candidates.isEmpty) {
      _showGoalHint('没有叫「$rest」的模型\n可选：${labels.values.join('、')}');
      return true;
    }
    if (candidates.length > 1) {
      _showGoalHint(UiText.form('「{query}」匹配到多个模型：{names}\n请用完整名称', '"{query}" matched several models: {names}\nUse the full name', {'query': rest, 'names': candidates.join(UiText.zh ? '、' : ', ')}));
      return true;
    }
    final target =
        choices.firstWhere((c) => labels[c.modelId] == candidates.first);
    _applyModelChoice(target);
    _showGoalHint(L10n.str.ut_5b97d3e6a4(labels[target.modelId] ?? ''));
    return true;
  }

  /// `/export`：把当前会话复制到剪贴板，并指出执行日志文件的位置。
  /// 不弹保存框、不新造格式——剪贴板是终端用户最容易接住的落点，
  /// 日志则已经由 tracer 落成 NDJSON，指路比再造一份导出器更准。
  bool _exportConversation() {
    final text = formatConversationForExport(ref.read(agentProvider).chatItems);
    if (text.isEmpty) {
      _showGoalHint(
          UiText.t('当前会话还没有可导出的内容', 'Nothing to export from this session'));
      return true;
    }
    Clipboard.setData(ClipboardData(text: text));
    final chars = text.characters.length;
    AgentTracer.instance.tracePath().then((path) {
      if (!mounted) return;
      _showGoalHint(path == null
          ? L10n.str.ut_7fb66c7378(chars)
          : L10n.str.ut_a1c44d88d9(chars, path));
    }).catchError((Object e) {
      if (!mounted) return;
      _showGoalHint(L10n.str.ut_5cf729e87e(chars, e));
    });
    return true;
  }

  // ==================== 终端右键菜单动作 ====================

  /// 终端右键里需要页面能力的动作：Agent / 片段 / SFTP / 审计。
  /// 纯本地动作（复制、清屏、字号、保存）在 TerminalView 内部完成。
  Future<void> _handleTerminalMenuIntent(
    tp.TerminalTab? tab,
    TerminalMenuIntent intent,
    String text, {
    String? paneId,
  }) async {
    switch (intent) {
      case TerminalMenuIntent.sendToAgent:
        _putIntoAgentInput(tab, agentExplainPrompt(text));
        break;
      case TerminalMenuIntent.askError:
        _putIntoAgentInput(tab, agentErrorPrompt(text));
        break;
      case TerminalMenuIntent.askBlock:
        _putIntoAgentInput(tab, agentBlockPrompt(text));
        break;
      case TerminalMenuIntent.saveSnippet:
        await _saveSelectionAsSnippet(text);
        break;
      case TerminalMenuIntent.openSftp:
        if (tab == null || tab.isLocal) return;
        setState(() {
          _tabSftpInitialPath[tab.id] = text; // 空串表示回到默认目录
          _tabSftpVisible[tab.id] = true;
        });
        break;
      case TerminalMenuIntent.openAudit:
        final hostId = tab?.hostId;
        if (hostId == null || hostId.isEmpty) return;
        context.push('/audit-log?hostId=${Uri.encodeComponent(hostId)}');
        break;
      case TerminalMenuIntent.viewChanges:
        final hostId = tab?.hostId;
        if (hostId == null || hostId.isEmpty) return;
        context.push('/change-records?hostId=${Uri.encodeComponent(hostId)}');
        break;
      case TerminalMenuIntent.showHistory:
        _showCommandHistory(paneId: paneId);
        break;
    }
  }

  /// 只把内容放进 Agent 输入框，不自动发送：右键是"帮我看看"，不是"替我执行"
  void _putIntoAgentInput(tp.TerminalTab? tab, String prompt) {
    final tabId = tab?.id ?? _currentTabId ?? '';
    setState(() {
      _tabAiInputText[tabId] = prompt;
      // 右键的可能是后台 tab：只展开它自己的面板，不写全局默认、不落盘
      _setAiPanelVisible(tabId, true, updateDefault: false);
    });
    clearTopToast();
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(UiText.t('已放入 Agent 输入框', 'Moved into the Agent input'),
            style: const TextStyle(fontSize: fSmall)),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
      ),
    );
  }

  Future<void> _saveSelectionAsSnippet(String command) async {
    if (command.trim().isEmpty) return;
    final tc = ThemeColors.of(context);
    final controller =
        TextEditingController(text: UiText.t('终端命令', 'Terminal command'));
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(UiText.t('存为命令片段', 'Save as command snippet'),
            style: TextStyle(color: tc.textMain, fontSize: fBody)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              style: TextStyle(color: tc.textMain, fontSize: fBody),
              decoration: InputDecoration(
                isDense: true,
                labelText: UiText.t('片段名称', 'Snippet name'),
                labelStyle: TextStyle(color: tc.textSub, fontSize: fSmall),
              ),
              onSubmitted: (value) => Navigator.of(ctx).pop(value),
            ),
            const SizedBox(height: 10),
            Text(
              command,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: kMonoFontFamily,
                fontFamilyFallback: kMonoFontFallback,
                fontSize: fMono,
                color: tc.textSub,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: Text(UiText.t('保存', 'Save')),
          ),
        ],
      ),
    );
    controller.dispose();
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    await SnippetsDao.upsert(CommandSnippet.create(
      id: 'snippet_${DateTime.now().microsecondsSinceEpoch}',
      name: trimmed,
      command: command,
      description: UiText.t('来自终端右键', 'From the terminal context menu'),
    ));
    await SnippetsDao.loadCache();
    if (!mounted) return;
    clearTopToast();
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(L10n.str.ut_e77b2cd18c(trimmed),
            style: const TextStyle(fontSize: fSmall)),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
      ),
    );
  }

  void _showCommandHelp() {
    final tc = ThemeColors.of(context);
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(UiText.t('Agent 命令', 'Agent commands')),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final c in kSlashCommands)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 92,
                        child: Text(
                          c.command,
                          style: TextStyle(
                            color: tc.brand,
                            fontFamily: kMonoFontFamily,
                            fontFamilyFallback: kMonoFontFallback,
                            fontSize: fSmall,
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          c.displayDescription,
                          style: TextStyle(
                            color: tc.textSub,
                            fontSize: fMicro,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 4),
              Text(
                UiText.t('输入 / 可搜索全部命令与运维模板；↑↓ 切换、Tab 选择、Enter 执行。',
                    'Type / to search all commands and runbooks; ↑↓ to move, Tab to select, Enter to run.'),
                style: TextStyle(color: tc.textSub, fontSize: fMicro),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(UiText.t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  /// `/goal` 命令。子命令与目标文本的消歧见 [parseGoalCommand]。
  bool _handleGoalCommand(String? rest, {required bool isConnected}) {
    final notifier = ref.read(agentProvider.notifier);
    final hostId = ref.read(agentProvider).hostId ?? 'local';
    final cmd = parseGoalCommand(rest);
    final existing = notifier.goalFor(hostId);

    switch (cmd.sub) {
      case null:
        if (cmd.objective.isEmpty) {
          _showGoalHint(existing == null
              ? '用法：/goal <目标> 开始；/goal pause | resume | edit <新目标> | done | clear'
              : '${existing.objective}\n状态 ${existing.status.name} · '
                  '轮次 ${existing.roundsUsed}/${existing.maxRounds}'
                  '${(existing.note ?? '').isEmpty ? '' : ' · ${existing.note}'}');
          return true;
        }
        if (existing?.isActive == true) {
          _showGoalHint('已有进行中的目标：${existing!.objective}\n'
              '先 /goal done 结束，或 /goal edit <新目标> 改写');
          return true;
        }
        final created = notifier.createGoal(hostId, cmd.objective);
        if (created == null) {
          _showGoalHint('目标文本不能为空');
          return true;
        }
        // 立刻跑第一轮：`/goal xxx` 的语义是"开始"，不是"先记下来"
        _sendToAgent(buildGoalContinuationPrompt(created),
            isConnected: isConnected);
        return true;
      case 'pause':
        _showGoalHint(notifier.pauseGoal(hostId) ? '目标已暂停，不再自动续跑' : '没有进行中的目标');
        return true;
      case 'resume':
        // 失败原因（预算用尽 / 未连接 / 不在本会话）由 resumeGoal 写进 error
        _showGoalHint(
            notifier.resumeGoal(hostId) ? '目标已恢复，接着跑下一轮' : '目标未能恢复，原因见上方提示');
        return true;
      case 'edit':
        if (cmd.objective.isEmpty) {
          _showGoalHint('用法：/goal edit <新目标>');
          return true;
        }
        _showGoalHint(notifier.editGoal(hostId, cmd.objective)
            ? '目标已改写（已用轮次继续累计，编辑不能重置预算）'
            : '当前没有目标可改写；用 /goal <目标> 新建');
        return true;
      case 'done':
        _showGoalHint(notifier.finishGoal(hostId) ? '目标已结束' : '没有进行中的目标');
        return true;
      case 'clear':
        notifier.clearGoal(hostId);
        _showGoalHint('目标记录已清除');
        return true;
      default:
        return false;
    }
  }

  // ==================== 斜杠命令 ====================
  /// 处理斜杠命令，返回 true 表示已处理（不再发送）
  bool _handleSlashCommand(String command, {required bool isConnected}) {
    final l10n = AppLocalizations.of(context)!;
    // 命令名与参数分开取：整串 lowercase 会毁掉用户的目标原文，
    // 而"首个 / 就当命令"会让 /etc/nginx 这类路径没法发给模型
    final parsed = parseSlashCommand(
      command,
      knownNames: kSlashCommands.map((c) => c.command),
    );
    if (parsed == null) return false;
    switch (parsed.name) {
      case '/new':
        _autoScrollChat = true;
        ref.read(agentProvider.notifier).newSession();
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(l10n.terminalSessionCreated,
                style: const TextStyle(fontSize: fBody)),
            duration: const Duration(seconds: 1),
          ),
        );
        return true;
      case '/goal':
        return _handleGoalCommand(parsed.rest, isConnected: isConnected);
      case '/plan':
        final objective = (parsed.rest ?? '').trim();
        if (objective.isEmpty) {
          _showGoalHint('用法：/plan <要计划的目标>');
          return true;
        }
        _runPlanOnly(objective, isConnected: isConnected);
        return true;
      case '/model':
        return _handleModelCommand(parsed.rest);
      case '/permission':
        final ui = AgentUiText.of(context);
        final current = ref.read(agentProvider).permissionMode;
        final wanted = parsePermissionMode(parsed.rest);
        if ((parsed.rest ?? '').trim().isEmpty) {
          _showGoalHint(
              '${ui.permissionModeCurrent(ui.permissionModeLabel(current))}\n'
              '${ui.permissionModeUsage}');
          return true;
        }
        if (wanted == null) {
          _showGoalHint(ui.permissionModeUsage);
          return true;
        }
        _applyPermissionMode(wanted);
        return true;
      case '/help':
        _showCommandHelp();
        return true;
      case '/export':
        return _exportConversation();
      case '/compact':
        // §5-V8：压缩会并发起第二条流并重写引擎的对话历史，任务运行中做这件事
        // 会让正在跑的 ReAct 循环看到被改写过的历史。输入框运行中本就禁用，
        // 但目标模式会自动续跑，这个窗口被打开了，所以显式挡住。
        if (ref.read(agentProvider).isRunning) {
          _showGoalHint(UiText.t('任务进行中不能压缩记忆，请先停止任务',
              'Cannot compact memory while a task is running — stop it first'));
          return true;
        }
        if (!isConnected) {
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(l10n.terminalConnectTerminalFirst,
                  style: const TextStyle(fontSize: fBody)),
              duration: const Duration(seconds: 1),
            ),
          );
          return true;
        }
        if (!_checkAIModelConfigured()) {
          _showAIModelNotConfiguredHint();
          return true;
        }
        // 用户主动要求压缩：跳过净收益门控与迟滞带，必须真的执行
        ref
            .read(agentProvider.notifier)
            .compact(null, CompactTrigger.manual)
            .then((_) {
          if (!mounted) return;
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(l10n.terminalCompactionDone,
                  style: const TextStyle(fontSize: fBody)),
              duration: const Duration(seconds: 1),
            ),
          );
        }).catchError((e) {
          if (!mounted) return;
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(l10n.terminalCompactionFailed('$e'),
                  style: const TextStyle(fontSize: fBody)),
              duration: const Duration(seconds: 2),
            ),
          );
        });
        return true;
      default:
        // 未知斜杠命令：当作普通文本发送
        return false;
    }
  }

  // ==================== 底部栏 ====================
  /// 清单是否正贴底常驻（运行 / 暂停 / 待确认）。
  ///
  /// 会话流里那份 `PlanPanel` 据此抑制，避免同一份计划同屏出现两次。
  /// 条件必须是任务状态而不是"是否存在贴底卡"这个布尔值：终态后贴底卡消失，
  /// 会话流那份要恢复显示，否则历史回看时清单两处都看不见。
  bool get _planPinnedActive {
    final s = ref.read(agentProvider);
    return s.currentTask != null &&
        (s.isRunning ||
            s.status == AgentStatus.paused ||
            s.status == AgentStatus.waitingConfirm);
  }

  /// 常驻批准条要接住的待确认命令（引擎优先，其次手动播放），无则 null。
  /// 与命令卡片渲染处（buildEventContent）的合并口径保持一致。
  String? _pendingConfirmForBar(AgentState agentState, tp.TerminalTab? tab) {
    final engine = agentState.isWaitingConfirm
        ? agentState.pendingConfirmCommand
        : null;
    if (engine != null && engine.isNotEmpty) return engine;
    final manual =
        tab == null ? _pendingConfirmCommand : _tabPendingConfirm[tab.id];
    return (manual == null || manual.isEmpty) ? null : manual;
  }

  /// 竖屏手机批准入口：风险卡片底部的 Run/Cancel 在 140-220px 的聊天视口里
  /// 滚不出来（真机实测），这里把同一对动作钉在底栏（永远可见）。
  Widget _buildPinnedConfirmBar(ThemeColors tc, AgentState agentState,
      String command, tp.TerminalTab? tab) {
    final ui = AgentUiText.of(context);
    final singleLine = command.replaceAll(RegExp(r'\s*\n\s*'), ' ');
    // 归属判定只用传入的 per-tab 状态：非活跃 tab 的底栏也在工作区里构建，
    // 此时 ref.read(agentProvider) 拿到的是活跃 tab 的状态（R3），会认错来源。
    final isEngine = agentState.isWaitingConfirm &&
        agentState.pendingConfirmCommand == command.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        decoration: BoxDecoration(
          color: tc.warn.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(rSmall),
          border: Border.all(color: tc.warn.withValues(alpha: 0.4)),
        ),
        child: Row(
          children: [
            Icon(Icons.warning_amber, size: 14, color: tc.warn),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                singleLine,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: fMicro,
                  color: tc.warn,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 6),
            _clickable(
              onTap: () {
                if (isEngine) {
                  ref.read(agentProvider.notifier).rejectCommand();
                } else if (tab != null) {
                  setState(() => _tabPendingConfirm[tab.id] = null);
                } else {
                  setState(() => _pendingConfirmCommand = null);
                }
              },
              // WP5：批准条按钮命中区 ≥ 40dp（README.md:66 手机触控目标下限）。
              // _clickable 不扩命中区，高度只能由 child 自己给。
              child: Container(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: tc.surface,
                  borderRadius: BorderRadius.circular(rSmall),
                  border: Border.all(color: tc.border),
                ),
                child: Text(ui.cancel,
                    style: TextStyle(
                        fontSize: fSmall,
                        color: tc.textSub,
                        fontWeight: FontWeight.w500)),
              ),
            ),
            const SizedBox(width: 4),
            _clickable(
              onTap: () {
                if (isEngine) {
                  ref.read(agentProvider.notifier).confirmCommand();
                } else if (tab != null) {
                  _executeLineDirectly(command, true, tab);
                }
              },
              child: Container(
                // 同上：确认执行也必须 ≥ 40dp 命中区（WP5）。
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: tc.warn.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(rSmall),
                  border: Border.all(color: tc.warn.withValues(alpha: 0.4)),
                ),
                child: Text(ui.confirmExecute,
                    style: TextStyle(
                        fontSize: fSmall,
                        color: tc.warn,
                        fontWeight: FontWeight.w600)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 底栏各层角色表（WP2，新增层先在这里选角色，再进 [resolveBottomStack]）：
  //
  //   层                    | 角色             | 手机行为（compactStack）        | 桌面
  //   ----------------------+------------------+---------------------------------+----------------
  //   待确认批准条          | 常驻·最高优先    | 出现时其余常驻层让位，永远可见  | 不变
  //   ReconnectingBanner    | 互斥（连接横幅） | 显示时压掉指标条，占一个高层名额| 不变
  //   MemoryCandidateCard   | 可折叠           | 32px 单行 chip（dense）         | 完整卡
  //   LiveOperationBar      | 常驻             | 占一个高层名额                   | 不变
  //   PlanPanel 贴底        | 可折叠           | 默认折叠为一行头部（含当前步）  | 按步数自动展开
  //   AgentGoalBanner       | 常驻·单行        | 与贴底清单同时在场时压成单行    | 两行
  //   模式胶囊（手机编排态）| 常驻（≤32）      | 不变                            | —
  //   AIPromptInput         | 常驻             | 单行起步，随输入长高            | 同左
  //   AgentMetricsBar       | 常驻·单行        | 见 WP3                          | 不变
  //
  // 规则见 ai_bottom_stack.dart 文件头（R-A 高层至多 2 个 / R-B 折叠一行化 /
  // R-C 运行中不双报状态）。决策逻辑是纯函数，这里只做渲染映射。
  Widget _buildBottomBar(AgentState agentState, tp.TerminalTab? tab) {
    final isConnected = tab?.isConnected == true;
    // 端点状态已注入 API Key；当前模型优先取活跃 host 实际使用的配置
    final endpoints = ref.watch(aiEndpointsProvider);
    final currentModel =
        ref.read(agentProvider.notifier).modelConfig ?? _currentModelConfig;
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    // 斜杠建议里同时列出运维模板：内置模板在读取时才本地化，避免把首次
    // 启动语言固化到持久化数据里。
    final runbooks =
        BuiltinRunbookI18n.localizeAll(ref.watch(runbooksProvider));
    final slashExtras = <SlashCommand>[
      for (final rb in runbooks)
        SlashCommand(
          '/${rb.name}',
          rb.description ?? '',
          isTemplate: true,
          leadingIcon: materialIconForRunbookIcon(rb.icon),
          badge: rb.type == RunbookType.agent
              ? 'AI'
              : l10n.terminalRunbookTypeCommand,
          searchText: '${rb.name} ${rb.description ?? ''}',
          onSelect: () => _runRunbook(rb),
        ),
    ];
    final List<PlanStep> pinnedPlan = agentState.chatItems.isNotEmpty &&
            agentState.chatItems.last.role == 'assistant'
        ? _findLatestPlan(agentState.chatItems.last.events)
        : const [];
    // WP2：手机竖屏压缩底栏栈；桌面（compactStack=false）原样透传。
    final compactStack = _isMobile;
    final pendingConfirm = _pendingConfirmForBar(agentState, tab);
    final liveOperationActive = agentState.currentTask != null &&
        (agentState.isRunning ||
            agentState.status == AgentStatus.paused ||
            agentState.status == AgentStatus.waitingConfirm);
    final layers = resolveBottomStack(
      compact: compactStack,
      approvalPending: pendingConfirm != null,
      reconnecting: _reconnectingHostLabel != null,
      liveOperation: liveOperationActive,
      planPinned: _planPinnedActive && pinnedPlan.isNotEmpty,
      goal: agentState.goal != null,
      memoryCandidates: agentState.pendingMemoryCandidates != null,
      hasTask: agentState.currentTask != null,
    );
    return Container(
      // 输入坞与 AI 面板同用 canvas 底（不再用 s1 卡片底，否则底坞像一块贴在
      // 面板下的独立卡片），上沿是一条 `line` 实线，不是发丝线。四边内边距
      // 统一 [_kAiPanelHPad] = [_kDockVPad] = 14：方案页 `.dock` 的
      // `10px 14px 10px` 上下左右不同档，真机上沿/下沿比左右窄 4dp，看着不齐。
      padding: const EdgeInsets.all(_kAiPanelHPad),
      // 底部 inset 不在此处补偿：移动端这一栏下方还有快捷按键行，由它统一顶开
      // 手势导航条；键盘弹出时快捷行隐藏，但那时 IME 已经盖住导航条区域。
      // 注意：保持 BoxDecoration + Border(top)（test/bottom_stack_budget_test
      // 的 `_bottomBarFinder` 靠这个形状定位底栏），不要改成渐变或嵌套边框。
      decoration: BoxDecoration(
        color: tc.bg,
        border: Border(top: BorderSide(color: tc.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 待确认命令的常驻批准条。
          //
          // 卡片里的 Run/Cancel 是风险面板的最后一个子节点，而竖屏手机聊天视口
          // 只有 140-220px（真机实测 [0,1043][1080,1923] 的面板里视口仅到 y=1299），
          // 按钮排在折线以下就点不到——高危命令在手机上只能被拒绝或等 10 分钟超时
          // 自动拒绝。批准入口必须落在「永远可见」的区域：运行条下方、输入框上方。
          // 卡片内的按钮保留，桌面端仍与影响说明同屏。
          // 两种待确认来源都要接住：引擎自动流程（enginePendingConfirm）与
          // 手动播放（_tabPendingConfirm），口径与卡片渲染处一致。
          if (layers.approvalBar)
            _buildPinnedConfirmBar(tc, agentState, pendingConfirm!, tab),
          // 重连状态
          if (layers.reconnecting)
            ReconnectingBanner(
              tc: tc,
              hostLabel: _reconnectingHostLabel!,
            ),
          // 记忆候选卡片：任务成功结束后出现，不阻塞任何流程；用户勾选写入
          // 或忽略后消失。放在底部常驻区以保证手机竖屏也能看到。
          // key 绑定 taskId：taskId 是引擎为每个任务生成的 UUIDv4，一批候选
          // 恰来自一个成功任务，因此每个批次唯一。没有 key 时 Element 会被
          // 复用，新批次沿用旧勾选/编辑状态（批次更长还会 RangeError）。
          if (layers.memory)
            MemoryCandidateCard(
              key: ValueKey(
                agentState.pendingMemoryCandidates!.taskId ??
                    identityHashCode(agentState.pendingMemoryCandidates!),
              ),
              batch: agentState.pendingMemoryCandidates!,
              dense: compactStack,
              onCommit: (selected, shareToGroup) async {
                final scope = _currentTabId;
                if (scope == null) {
                  return const HostMemoryCommitResult(
                      written: 0, droppedReasons: ['当前没有活动会话，未写入']);
                }
                return ref.read(agentProvider.notifier).commitMemoryCandidates(
                    scope, agentState.pendingMemoryCandidates!, selected,
                    shareToGroup: shareToGroup);
              },
              onDismiss: () {
                final scope = _currentTabId;
                if (scope == null) return;
                ref.read(agentProvider.notifier).dismissMemoryCandidates(scope);
              },
            ),
          // 常驻运行条：目标 / 阶段 / 步数 / 计时 / 计划进度 / 暂停停止
          if (layers.liveOperation)
            LiveOperationBar(
              task: agentState.currentTask,
              status: agentState.status,
              tc: tc,
              plan: pinnedPlan,
              dense: compactStack,
              onPause: () => ref.read(agentProvider.notifier).pause(),
              onResume: () => ref.read(agentProvider.notifier).resume(),
              onStop: () => ref.read(agentProvider.notifier).cancel(),
              onOpenTerminal: () {
                setState(() => _setAiPanelVisible(_currentTabId, false));
                SettingsDao.set('aiPanelVisible', false);
              },
            ),
          // 执行清单贴底常驻：运行中"我现在在哪"的锚点，跟着消息流滚走等于没有。
          // 限高 168 卡内滚动，长计划不会把输入框顶出屏幕。手机竖屏默认折叠成
          // 一行头部（R-B，头部带当前步），点开才展开。
          if (layers.plan)
            PlanPanel(
              steps: pinnedPlan,
              tc: tc,
              maxHeight: 168,
              initiallyCollapsed: compactStack,
              // 贴底清单在 paused / waitingConfirm 时仍然显示，
              // 那种状态下引擎没有推进，图标必须定格（否则永远闪）。
              pulseInProgress: agentState.isRunning,
            ),
          // 目标行：清单之下、输入框之上（参考图顺序）。运行中输入框禁用，
          // 暂停/编辑/结束必须在这里可点，只给 /goal 命令等于没法中途停下。
          if (layers.goal)
            AgentGoalBanner(
              goal: agentState.goal!,
              tc: tc,
              dense: layers.goalDense,
              onPause: () => ref
                  .read(agentProvider.notifier)
                  .pauseGoal(agentState.goal!.hostId),
              onResume: () => ref
                  .read(agentProvider.notifier)
                  .resumeGoal(agentState.goal!.hostId),
              onFinish: () {
                final g = agentState.goal!;
                final notifier = ref.read(agentProvider.notifier);
                if (g.status == AgentGoalStatus.finished) {
                  notifier.clearGoal(g.hostId);
                } else {
                  notifier.finishGoal(g.hostId);
                }
              },
              onEdit: (text) => ref
                  .read(agentProvider.notifier)
                  .editGoal(agentState.goal!.hostId, text),
            ),
          // 输入框上方快捷工具栏（桌面端）：模式胶囊 + 6 个 30px 图标按钮
          // （日志 / 历史 / 新建会话 / 联网搜索 / 运维模板 / 多机编排），右侧运行状态。
          //
          // 左侧是模式胶囊 + 6 个 30px 图标按钮（固定约 360px），右侧是运行状态。
          // AI 面板拖到 370px 以下时 Spacer 被挤成负值，整行 RenderFlex overflow，
          // 最右边的按钮直接出了可视区、点不到。改成「左侧整组可横向滚动 +
          // spaceBetween」：宽度够时贴左排布、状态贴右，不够时按钮能滚出来，
          // 而不是消失。
          //
          // 移动端整行不渲染，6 个动作折进输入框底部的工具菜单
          // （[_AgentToolMenu]）。这一行在手机上没有信息量：模式胶囊不编排时
          // 只是一个「Agent」字样；右侧的「思考中/执行中」与常驻运行条
          // LiveOperationBar 的阶段重复。
          if (!_isMobile)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Agent / 编排模式胶囊
                        _ModeCapsule(
                          isOrchestratorMode: agentState.isOrchestratorMode,
                          connectedCount: ref
                              .read(tp.terminalProvider)
                              .tabs
                              .where((t) => t.isConnected && !t.isLocal)
                              .length,
                          totalHosts: HostsDao.cached.length,
                          onTap: agentState.isOrchestratorMode
                              ? () => _showOrchestratorHosts(tc)
                              : null,
                        ),
                        // 与图标之间的统一间隙 4（此前是 6，模式胶囊到首个
                        // 图标比图标彼此之间多 2dp，整行看上去一浓一淡）。
                        const SizedBox(width: 4),
                        // 日志按钮
                        _buildToolbarIconButton(
                          icon: Icons.terminal_outlined,
                          tooltip: l10n.terminalAgentLog,
                          onTap: () => _showAgentLogDialog(context),
                          tc: tc,
                        ),
                        const SizedBox(width: 4),
                        // 历史按钮
                        _buildToolbarIconButton(
                          icon: Icons.history_outlined,
                          tooltip: l10n.terminalSessionHistory,
                          onTap: () => _showSessionHistoryPanel(context),
                          tc: tc,
                        ),
                        const SizedBox(width: 4),
                        // 新建会话：不用先打开历史面板
                        _buildToolbarIconButton(
                          icon: Icons.add_comment_outlined,
                          tooltip: l10n.sessionNew,
                          onTap: _startNewSession,
                          tc: tc,
                        ),
                        const SizedBox(width: 4),
                        // 联网搜索切换（会话级，覆盖全局开关；下次任务生效）
                        _buildToolbarIconButton(
                          icon: Icons.travel_explore_rounded,
                          tooltip: agentState.isWebSearchEnabled
                              ? UiText.t('联网搜索：已启用（下次任务生效）',
                                  'Web search: on (applies to the next task)')
                              : UiText.t('联网搜索：未启用（点击启用，下次任务生效）',
                                  'Web search: off (click to enable, applies to the next task)'),
                          onTap: () {
                            ref.read(agentProvider.notifier).toggleWebSearch();
                          },
                          tc: tc,
                          active: agentState.isWebSearchEnabled,
                        ),
                        const SizedBox(width: 4),
                        // 运维模板（Runbook）
                        _buildToolbarIconButton(
                          icon: Icons.bolt_outlined,
                          tooltip: l10n.terminalRunbookTemplates,
                          onTap: () => _showRunbookTemplates(tc),
                          tc: tc,
                        ),
                        const SizedBox(width: 4),
                        // 多机编排开关
                        _buildToolbarIconButton(
                          icon: Icons.hub_outlined,
                          tooltip: agentState.isOrchestratorMode
                              ? l10n.orchExitMode
                              : l10n.orchEnterMode,
                          onTap: () {
                            ref
                                .read(agentProvider.notifier)
                                .toggleOrchestratorMode();
                          },
                          tc: tc,
                          active: agentState.isOrchestratorMode,
                        ),
                      ],
                    ),
                  ),
                ),
                // 运行状态指示
                if (agentState.isRunning)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: tc.brand.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(rFull),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 10,
                          height: 10,
                          child: CircularProgressIndicator(
                              strokeWidth: 1.5, color: tc.brand),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          agentState.status == AgentStatus.executing
                              ? UiText.t('执行中', 'Executing')
                              : UiText.t('思考中', 'Thinking'),
                          style: TextStyle(
                              fontSize: fMicro,
                              color: tc.brand,
                              fontWeight: FontWeight.w500),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          // 编排态的模式胶囊：手机工具栏整行撤了，但这里带的是活信息
          // （已连接主机数 + 雷达动画），点进去还要选机器，所以单独留下。
          if (_isMobile && agentState.isOrchestratorMode)
            _ModeCapsule(
              isOrchestratorMode: true,
              connectedCount: ref
                  .read(tp.terminalProvider)
                  .tabs
                  .where((t) => t.isConnected && !t.isLocal)
                  .length,
              totalHosts: HostsDao.cached.length,
              onTap: () => _showOrchestratorHosts(tc),
            ),
          // 工具栏（或手机编排胶囊）到输入框：与坞顶 / 坞底同档 [_kDockVPad]。
          // 只有上方真的渲染了这一行才加这段间距：手机非编排态没有工具栏，
          // 坞顶 padding(14) 本身就是到输入框的距离，无条件再加一段会变成 28dp
          // （真机实测上 28 / 左右下 14，同一毛病在安卓端复现）。
          if (!_isMobile || agentState.isOrchestratorMode)
            const SizedBox(height: _kDockVPad),
          // 输入框（单行起步，随输入长到 5 行；不再按桌面/手机分两套起始行数）
          AIPromptInput(
            enabled: isConnected,
            isRunning: agentState.isRunning,
            hintText: _getInputHint(isConnected, agentState.isRunning,
                agentState.isOrchestratorMode,
                connecting: tab?.isConnecting == true),
            initialText: _tabAiInputText[tab?.id ?? _currentTabId ?? ''] ?? '',
            accentColor: tc.brand,
            isOrchestratorMode: agentState.isOrchestratorMode,
            permissionMode: agentState.permissionMode,
            onPermissionModeChanged: _applyPermissionMode,
            onFocusChanged: (focused) {
              setState(() => _aiInputFocused = focused);
            },
            onChanged: (text) {
              _tabAiInputText[tab?.id ?? _currentTabId ?? ''] = text;
            },
            onSlashCommand: (command) {
              return _handleSlashCommand(command, isConnected: isConnected);
            },
            slashExtras: slashExtras,
            onStop: () => ref.read(agentProvider.notifier).cancel(),
            onSend: (text) => _sendToAgent(text, isConnected: isConnected),
            onSteer: (text) => _steerToAgent(text, isConnected: isConnected),
            // 手机上工具栏撤了，6 个动作挪到权限胶囊右边这一枚图标胶囊里；
            // 桌面端只在右侧放「模型 · 档位」chip。
            footer: _isMobile
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _AgentToolMenu(
                        tc: tc,
                        webSearchOn: agentState.isWebSearchEnabled,
                        orchestratorOn: agentState.isOrchestratorMode,
                        onWebSearch: () =>
                            ref.read(agentProvider.notifier).toggleWebSearch(),
                        onOrchestrator: () => ref
                            .read(agentProvider.notifier)
                            .toggleOrchestratorMode(),
                        onAgentLog: () => _showAgentLogDialog(context),
                        onSessionHistory: () =>
                            _showSessionHistoryPanel(context),
                        onNewSession: _startNewSession,
                        onRunbook: () => _showRunbookTemplates(tc),
                      ),
                      const SizedBox(width: 6),
                      _buildModelCapsule(currentModel, endpoints, tc),
                    ],
                  )
                : _buildModelCapsule(currentModel, endpoints, tc),
          ),
          // 底边状态条：参考界面把数字放在输入框之下、贴着窗口底边，运行中与终态
          // 共用同一条。位置不随任务结束而改变，用户不用来回找数字。
          // WP2：重连横幅在场时手机压掉指标条（见 ai_bottom_stack.dart 角色表）。
          if (layers.metrics)
            AgentMetricsBar(
              task: agentState.currentTask!,
              tc: tc,
              contextWindow: currentModel?.effectiveContextWindow,
              running: agentState.isRunning,
            ),
        ],
      ),
    );
  }

  /// 输入框上方快捷工具栏里的 30px 图标按钮。
  ///
  /// 对齐 v4 `.iconbtn`：默认**透明底**、t3/t2 单色图标 —— 之前每枚都填
  /// `tc.surface`（s4，最亮一档控件底），六块亮灰方块排成一条，比输入框和
  /// 发送按钮还抢眼，整排像贴上去的按钮墙。开启态沿用顶栏 `_TopActButton`
  /// 的语言：s2（dataCard）底 + line 边 + t1 图标，中性色表达「已开」，不再
  /// 用 warn 橙（橙色留给「等待决定」：批准条与询问档）。
  Widget _buildToolbarIconButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    required ThemeColors tc,
    bool active = false,
  }) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: _clickable(
        onTap: onTap,
        child: AnimatedContainer(
          duration: animFast,
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: active ? tc.dataCard : Colors.transparent,
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border.all(
              color: active ? tc.border : Colors.transparent,
            ),
          ),
          child: Icon(icon,
              size: 15, color: active ? tc.textMain : tc.textSub),
        ),
      ),
    );
  }

  /// 输入框底部的模型 + 思考档位选择 chip（v4 `.selchip` + `.dot.ok`）。
  ///
  /// 方角 2、高 30（与左侧权限 chip、发送按钮同高，行内四边留白才能同档）、canvas 底 + `line` 边，名字前
  /// 一颗 5px 绿色圆点（v4 `.selchip .dot.ok`）。原先是透明底的全圆角胶囊，
  /// 在一排方角控件里是唯一的异形，也和方案页「绿点 + 等宽感中性 chip」不同。
  Widget _buildModelCapsule(
      AIModelConfig? currentModel, List<AIEndpoint> endpoints, ThemeColors tc) {
    final l10n = AppLocalizations.of(context)!;
    final choices = AIModelSelectionService.allChoices(endpoints);

    if (choices.isEmpty) {
      return Tooltip(
        message: l10n.aiModelEmptyTitle,
        child: InkWell(
          // 模型管理就在抽屉设置里，不再跳整页。
          onTap: () => _showNavDrawer(NavDrawer.sectionSettings, group: 'ai'),
          borderRadius: BorderRadius.circular(rXSmall),
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: tc.warn.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(rXSmall),
              border: Border.all(color: tc.warn.withValues(alpha: 0.4)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.warning_amber_rounded, size: 12, color: tc.warn),
                const SizedBox(width: 4),
                Text(
                  l10n.terminalConfigureModel,
                  style: TextStyle(fontSize: fMicro, color: tc.warn),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final currentChoice = currentModel == null
        ? null
        : AIModelSelectionService.findChoice(endpoints, currentModel.id);
    final labelBase =
        currentChoice?.displayName ?? currentModel?.name ?? l10n.terminalModel;
    // v4 `.selchip`：模型名后跟本地化的档位短名（`· 高` / `· High`）。
    // 档位来自 AIModelConfig.reasoningLabel（'High' 等固定英文），这里按
    // 当前语言映射；自定义档位原样保留。
    final effortLabel =
        _localizedReasoningLabel(currentModel?.reasoningLabel, l10n);

    String? currentTierLevel;
    if (currentChoice != null) {
      currentTierLevel = currentChoice.model
          .resolveReasoningTier(
              AIModelSelectionService.tierFor(currentChoice.modelId))
          ?.level;
    }

    return MenuAnchor(
      controller: _modelMenuController,
      alignmentOffset: const Offset(0, -8),
      style: MenuStyle(
        // v4 浮层材质：s3 底 + rFloat + line-strong，elevation 归零。
        backgroundColor: WidgetStatePropertyAll(tc.cardElevated),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        elevation: const WidgetStatePropertyAll(0),
        shadowColor: const WidgetStatePropertyAll(Colors.transparent),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rFloat),
            side: BorderSide(color: tc.borderStrong),
          ),
        ),
      ),
      menuChildren: [
        ModelPickerPanel(
          endpoints: endpoints,
          currentModelId: currentModel?.id,
          currentTierLevel: currentTierLevel,
          tc: tc,
          onModelSelected: (choice, tier) =>
              _applyModelChoice(choice, tier: tier),
          onTierSelected: _applyReasoningTier,
          onManage: () {
            _modelMenuController.close();
            _showNavDrawer(NavDrawer.sectionSettings, group: 'ai');
          },
          onDone: () => _modelMenuController.close(),
        ),
      ],
      builder: (context, controller, child) {
        return Tooltip(
          message: l10n.terminalModelAndReasoning,
          child: InkWell(
            borderRadius: BorderRadius.circular(rXSmall),
            onTap: () {
              if (_activeAgentBusy) {
                _showGoalHint(l10n.terminalModelLockedRunning);
                return;
              }
              controller.isOpen ? controller.close() : controller.open();
            },
            child: Container(
              // `.selchip`：高 30，与左侧权限 chip、发送按钮、工具栏按钮同高，
              // 在控件行里上下不再内缩（26 高居中时会比发送按钮矮 2dp，底边
              // 离输入框内壁比发送按钮多 2dp）。方角 2、canvas 底 + line 边，
              // 字 11、字距 .01em、t2/t3 色；名字前一颗 5px 绿点。
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: tc.bg,
                borderRadius: BorderRadius.circular(rXSmall),
                border: Border.all(color: tc.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 模型已配置：绿点表示「可用/在线」（v4 `.dot.ok`）。
                  Container(
                    width: 5,
                    height: 5,
                    decoration: BoxDecoration(
                      color: tc.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  // AI 面板拖窄后模型名必须可压缩，否则 Row 直接溢出。
                  // v4 `.selchip` 里档位短名是独立的一段：名字被省略号截掉时
                  // 档位仍要完整可见（`deepseek… · 高`，而不是 `deepseek… · …`）。
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 190),
                      child: Text(
                        labelBase,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          letterSpacing: 11 * 0.01,
                          color: tc.textSub,
                          height: 1.0,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                  if (effortLabel != null)
                    Text(
                      ' · $effortLabel',
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 11,
                        letterSpacing: 11 * 0.01,
                        color: tc.textSub,
                        height: 1.0,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ==================== 快捷按键行 ====================
  Widget _buildQuickKeysBar(tp.TerminalTab? activeTab) {
    final tc = ThemeColors.of(context);
    final isConnected = activeTab?.isConnected == true;
    // edge-to-edge 后窗口铺满整屏，手势导航条压在最后一行上，
    // 这一行是 Column 的最后一段，必须自己把底部 inset 顶开。
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    // 键表见 utils/quick_keys.dart（常用优先，含粘滞 Ctrl/Shift/Alt）。
    const keys = kQuickKeys;
    // 分组索引：前 8 个是导航/编辑高频键，用主色；中间修饰键另配色。
    const navCount = 8;

    return Container(
      height: 36 + bottomInset,
      padding: EdgeInsets.only(bottom: bottomInset),
      decoration: BoxDecoration(
        color: tc.card,
        border: Border(top: BorderSide(color: tc.hairline)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        itemCount: keys.length,
        separatorBuilder: (_, index) {
          // 导航键与修饰键之间、修饰键与 Ctrl 组合键之间各一条分隔线。
          if (index == navCount - 1 || index == navCount + 4 - 1) {
            return Container(
              width: 1,
              margin: const EdgeInsets.symmetric(vertical: 4),
              color: tc.hairline,
            );
          }
          return const SizedBox(width: 3);
        },
        itemBuilder: (context, index) {
          final key = keys[index];
          final isNav = index < navCount;
          final isSticky = key.isModifier;
          final sticky = _stickyModsFor(activeTab);
          final active = switch (key.modifier) {
            'ctrl' => sticky.ctrl,
            'shift' => sticky.shift,
            'alt' => sticky.alt,
            _ => false,
          };
          final onTap = !isConnected || activeTab == null
              ? null
              : isSticky
                  ? () => setState(() => _toggleStickyModifier(
                        activeTab, key.modifier!))
                  : () => _sendKey(key.sequence, activeTab);
          final bg = active
              ? tc.brand.withValues(alpha: 0.22)
              : isNav
                  ? tc.brand.withValues(alpha: isConnected ? 0.12 : 0.05)
                  : isSticky
                      ? tc.brand.withValues(alpha: isConnected ? 0.08 : 0.03)
                      : tc.surface;
          final fg = active
              ? tc.brand
              : isNav
                  ? (isConnected ? tc.brand : tc.textMuted)
                  : isSticky
                      ? (isConnected ? tc.brand : tc.textMuted)
                      : (isConnected ? tc.textSub : tc.textMuted);
          return _clickable(
            onTap: onTap,
            child: Container(
              // 方向键使用频率最高，给它更宽的点击区；其余键保持紧凑。
              constraints: key.wide
                  ? const BoxConstraints(minWidth: 52)
                  : const BoxConstraints(minWidth: 40),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(rXSmall),
                border: Border.all(
                  color: active
                      ? tc.brand.withValues(alpha: 0.6)
                      : isNav || isSticky
                          ? tc.brand.withValues(alpha: isConnected ? 0.3 : 0.1)
                          : tc.border,
                ),
              ),
              child: Center(
                child: Text(
                  key.label,
                  style: TextStyle(
                    fontSize: fMicro,
                    color: fg,
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontWeight: isNav || active ? FontWeight.w600 : FontWeight.w500,
                    height: 1.0,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  StickyModifiers _stickyModsFor(tp.TerminalTab? tab) =>
      (tab == null ? null : _tabStickyMods[tab.id]) ?? StickyModifiers.none;

  void _toggleStickyModifier(tp.TerminalTab tab, String modifier) {
    final current = _tabStickyMods[tab.id] ?? StickyModifiers.none;
    _tabStickyMods[tab.id] = current.toggle(modifier);
  }

  void _sendKey(String sequence, tp.TerminalTab? tab) {
    if (tab == null) return;
    if (tab.isLocal) {
      tab.localService?.writeToTerminal(sequence);
    } else {
      tab.service?.writeToTerminal(sequence);
    }
  }

  // ==================== 工具方法 ====================

  /// 编排模式主机清单浮层（底部弹出）
  void _showOrchestratorHosts(ThemeColors tc) {
    final tabs = ref.read(tp.terminalProvider).tabs;
    final connectedHostIds = <String>{};
    for (final t in tabs) {
      if (t.isConnected && !t.isLocal) {
        connectedHostIds.add(t.hostId);
      }
    }
    final allHosts = HostsDao.cached.toList();
    // 按分组聚合
    final grouped = <String, List<HostConfig>>{};
    for (final h in allHosts) {
      grouped.putIfAbsent(h.group, () => []).add(h);
    }
    final groupNames = grouped.keys.toList()..sort();

    showModalBottomSheet(
      context: context,
      backgroundColor: tc.cardElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(rMedium)),
      ),
      builder: (ctx) {
        return _OrchestratorHostsSheet(
          tc: tc,
          allHosts: allHosts,
          grouped: grouped,
          groupNames: groupNames,
          connectedHostIds: connectedHostIds,
          onExit: () {
            Navigator.of(ctx).pop();
            ref.read(agentProvider.notifier).disableOrchestratorMode();
          },
        );
      },
    );
  }

  /// 运维工作流选择浮层（从持久化的 Runbook 加载）
  void _showRunbookTemplates(ThemeColors tc) {
    final l10n = AppLocalizations.of(context)!;
    final runbooks = BuiltinRunbookI18n.localizeAll(ref.read(runbooksProvider));
    final grouped = <RunbookCategory, List<Runbook>>{};
    for (final rb in runbooks) {
      grouped.putIfAbsent(rb.category, () => []).add(rb);
    }
    const order = [
      RunbookCategory.inspection,
      RunbookCategory.security,
      RunbookCategory.deployment,
      RunbookCategory.troubleshooting,
      RunbookCategory.maintenance,
      RunbookCategory.custom,
    ];
    final categoryLabels = {
      RunbookCategory.inspection: l10n.runbookCategoryInspection,
      RunbookCategory.security: l10n.runbookCategorySecurity,
      RunbookCategory.deployment: l10n.runbookCategoryDeployment,
      RunbookCategory.troubleshooting: l10n.runbookCategoryTroubleshooting,
      RunbookCategory.maintenance: l10n.runbookCategoryMaintenance,
      RunbookCategory.custom: l10n.runbookCategoryCustom,
    };

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // 列表可以长到占满屏：交给框架先让开状态栏 / 刘海
      useSafeArea: true,
      backgroundColor: tc.cardElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(rMedium)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(
                  children: [
                    Icon(Icons.bolt, size: 16, color: tc.brand),
                    const SizedBox(width: 8),
                    Text(
                      l10n.runbooks,
                      style: TextStyle(
                        fontSize: fBody,
                        color: tc.textMain,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () {
                        // 「管理」和抽屉里是同一份工作流列表：先收面板，再开
                        // 抽屉的工作流分区。跳整页 /runbooks 等于同一个功能
                        // 有两个长相不同的页面。
                        Navigator.of(ctx).pop();
                        _showNavDrawer(NavDrawer.sectionRunbooks);
                      },
                      icon: const Icon(Icons.settings_outlined, size: 14),
                      label: Text(l10n.terminalManage),
                      style: TextButton.styleFrom(
                        foregroundColor: tc.brand,
                        minimumSize: const Size(0, 28),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: const TextStyle(fontSize: fSmall),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: tc.hairline),
              if (runbooks.isEmpty)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(vertical: 32, horizontal: 16),
                  child: Column(
                    children: [
                      Icon(Icons.auto_awesome_motion,
                          size: 40, color: tc.textSub),
                      const SizedBox(height: 8),
                      Text(l10n.terminalNoRunbooks,
                          style:
                              TextStyle(color: tc.textSub, fontSize: fSmall)),
                      const SizedBox(height: 4),
                      Text(l10n.terminalNoRunbooksHint,
                          style:
                              TextStyle(color: tc.textSub, fontSize: fMicro)),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    children: [
                      for (final cat in order)
                        if (grouped[cat] != null &&
                            grouped[cat]!.isNotEmpty) ...[
                          _buildRunbookSectionHeader(
                              tc, categoryLabels[cat]!, grouped[cat]!.length),
                          for (final rb in grouped[cat]!)
                            _buildRunbookTile(tc, ctx, rb),
                        ],
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRunbookSectionHeader(ThemeColors tc, String label, int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: fMicro,
              color: tc.textSub,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '$count',
            style: TextStyle(fontSize: fMicro, color: tc.textSub),
          ),
        ],
      ),
    );
  }

  Widget _buildRunbookTile(ThemeColors tc, BuildContext sheetCtx, Runbook rb) {
    final l10n = AppLocalizations.of(context)!;
    final isAgent = rb.type == RunbookType.agent;
    final typeColor = isAgent ? tc.brand : tc.ok;
    return ListTile(
      // 工作流图标统一经 RunbookIcon 映射（老 emoji 与 material:<name> 都认）；
      // 22 沿用被替换的 emoji 字号档位。
      leading: RunbookIcon(icon: rb.icon, size: 22, color: typeColor),
      title: Row(
        children: [
          Flexible(
            child: Text(
              rb.name,
              style: TextStyle(
                fontSize: fBody,
                color: tc.textMain,
                fontWeight: FontWeight.w500,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: typeColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(rXSmall),
              border: Border.all(color: typeColor.withValues(alpha: 0.5)),
            ),
            child: Text(
              isAgent ? 'AI' : l10n.terminalRunbookTypeCommand,
              style: TextStyle(color: typeColor, fontSize: fMicro),
            ),
          ),
        ],
      ),
      subtitle: Text(
        rb.description ?? '',
        style: TextStyle(fontSize: fSmall, color: tc.textSub),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: () {
        Navigator.of(sheetCtx).pop();
        _runRunbook(rb);
      },
    );
  }

  /// 运维模板的统一执行入口：斜杠建议浮层与工具栏弹层共用，
  /// 避免两条入口在 agent / command 分流上产生行为差异。
  void _runRunbook(Runbook rb) {
    if (rb.type == RunbookType.agent) {
      _sendRunbookPrompt(rb);
    } else {
      _sendRunbookCommand(rb);
    }
  }

  // ==================== 命令面板（Ctrl+K）====================
  /// 零占位导航的统一入口：主机 / 快捷命令 / 工作流 / 页面 / 操作。
  /// 数据全部来自同步缓存（Dao.cached），面板即时可用，不等异步。
  void _showCommandPalette() {
    CommandPalette.show(context, entries: _buildPaletteEntries());
  }

  List<CommandPaletteEntry> _buildPaletteEntries() {
    final entries = <CommandPaletteEntry>[];
    final l10n = AppLocalizations.of(context)!;
    final activeTab = ref.read(tp.terminalProvider).activeTab;

    // —— 操作 ——
    void op(String label, IconData icon, VoidCallback run,
            {List<String> keywords = const []}) =>
        entries.add(CommandPaletteEntry(
          label: label,
          icon: icon,
          group: UiText.t('操作', 'Actions'),
          onRun: run,
          keywords: keywords,
        ));

    op(UiText.t('新建连接', 'New connection'), Icons.add_circle_outline,
        _showAddHostDialog,
        keywords: const ['new', 'tab', 'host', '新建', '标签']);
    if (activeTab != null) {
      op(UiText.t('重连当前标签', 'Reconnect tab'), Icons.refresh_rounded,
          () => _reconnectTab(activeTab),
          keywords: const ['reconnect']);
      op(
        _effectiveAiVisible(activeTab.id)
            ? UiText.t('收起 AI 面板', 'Collapse AI panel')
            : UiText.t('展开 AI 面板', 'Expand AI panel'),
        Icons.auto_fix_high,
        () => setState(() => _setAiPanelVisible(
            activeTab.id, !_effectiveAiVisible(activeTab.id))),
        keywords: const ['ai', 'panel'],
      );
      op(
        _isFocusModeFor(activeTab.id)
            ? UiText.t('退出专注模式', 'Exit focus mode')
            : UiText.t('专注模式', 'Focus mode'),
        Icons.fullscreen_rounded,
        _toggleFocusMode,
        keywords: const ['focus'],
      );
      op(
        _monitorVisibleFor(activeTab)
            ? UiText.t('隐藏服务器监控', 'Hide monitor')
            : UiText.t('显示服务器监控', 'Show monitor'),
        Icons.monitor_heart_outlined,
        () => setState(() =>
            _tabMonitorVisible[activeTab.id] = !_monitorVisibleFor(activeTab)),
        keywords: const ['monitor'],
      );
      if (!activeTab.isLocal) {
        op(
          (_tabSftpVisible[activeTab.id] ?? false)
              ? UiText.t('关闭 SFTP 面板', 'Close SFTP')
              : UiText.t('打开 SFTP 面板', 'Open SFTP'),
          Icons.folder_outlined,
          () {
            if (_isMobile) {
              context.push('/sftp/${activeTab.hostId}');
            } else {
              setState(() => _tabSftpVisible[activeTab.id] =
                  !(_tabSftpVisible[activeTab.id] ?? false));
            }
          },
          keywords: const ['files', '文件'],
        );
        op(UiText.t('端口转发', 'Port forwarding'), Icons.swap_horiz_rounded,
            _showPortForwardDialog,
            keywords: const ['port', 'forward', 'tunnel']);
      }
    }
    op(UiText.t('命令历史', 'Command history'), Icons.history_rounded,
        _showCommandHistory,
        keywords: const ['history']);
    op(UiText.t('会话历史', 'Session history'), Icons.chat_bubble_outline,
        () => _showSessionHistoryPanel(context),
        keywords: const ['session']);
    op(UiText.t('新建 AI 会话', 'New AI session'), Icons.add_comment_outlined,
        _startNewSession,
        keywords: const ['session', 'new']);
    // 快捷工具栏（桌面）与手机工具胶囊之外，命令面板也给出同一组 AI 动作的检索入口。
    op(UiText.t('Agent 日志', 'Agent logs'), Icons.terminal_outlined,
        () => _showAgentLogDialog(context),
        keywords: const ['agent', 'log']);
    op(UiText.t('联网搜索', 'Web search'), Icons.travel_explore_rounded,
        () => ref.read(agentProvider.notifier).toggleWebSearch(),
        keywords: const ['web', 'search']);
    op(l10n.terminalRunbookTemplates, Icons.bolt_outlined,
        () => _showRunbookTemplates(ThemeColors.of(context)),
        keywords: const ['runbook', 'template']);
    op(
        ref.read(agentProvider).isOrchestratorMode
            ? l10n.orchExitMode
            : l10n.orchEnterMode,
        Icons.hub_outlined,
        () => ref.read(agentProvider.notifier).toggleOrchestratorMode(),
        keywords: const ['orchestrator', 'multi']);

    // —— 整页 ——
    // 只有台账留在这里：它是多列的规则编辑，塞进 600 宽的抽屉会被挤成一团。
    // 五个功能板块一律指到抽屉，不给同一个功能第二个目的地。
    void page(String label, String route, IconData icon,
            {List<String> keywords = const []}) =>
        entries.add(CommandPaletteEntry(
          label: label,
          icon: icon,
          group: UiText.t('整页', 'Full page'),
          onRun: () => context.push(route),
          keywords: keywords,
        ));

    // 五个功能板块都在抽屉里，命令面板也把路指到同一个地方 —— 不给同一件事
    // 第二个目的地（整页 /hosts /snippets /settings…）。
    void section(String label, String id, IconData icon,
            {String? group, List<String> keywords = const []}) =>
        entries.add(CommandPaletteEntry(
          label: label,
          icon: icon,
          group: UiText.t('抽屉', 'Drawer'),
          onRun: () => _showNavDrawer(id, group: group),
          keywords: keywords,
        ));

    section(
        UiText.t('主机管理', 'Hosts'), NavDrawer.sectionHosts, Icons.dns_outlined,
        keywords: const ['server', 'hosts', '服务器']);
    section(UiText.t('快捷命令', 'Snippets'), NavDrawer.sectionSnippets,
        Icons.bolt_outlined,
        keywords: const ['snippet', 'commands']);
    section(UiText.t('运维工作流', 'Runbooks'), NavDrawer.sectionRunbooks,
        Icons.checklist_outlined,
        keywords: const ['runbook', 'workflow']);
    section(UiText.t('操作审计', 'Audit log'), NavDrawer.sectionAudit,
        Icons.fact_check_outlined,
        keywords: const ['audit']);
    section(UiText.t('设置', 'Settings'), NavDrawer.sectionSettings,
        Icons.settings_outlined,
        keywords: const ['settings']);
    section(UiText.t('AI 模型设置', 'AI model settings'), NavDrawer.sectionSettings,
        Icons.psychology_outlined,
        group: 'ai', keywords: const ['agent', 'model']);
    page(UiText.t('变更记录', 'Change records'), '/change-records',
        Icons.receipt_long_outlined,
        keywords: const ['changes']);

    // —— 主机 ——
    final groupHosts = UiText.t('主机', 'Hosts');
    for (final host in HostsDao.cached) {
      entries.add(CommandPaletteEntry(
        label: host.name,
        subtitle: '${host.username}@${host.host}',
        icon: Icons.dns,
        group: groupHosts,
        keywords: [host.host, host.username],
        onRun: () => _openHostTab(host),
      ));
    }

    // —— 快捷命令 ——
    for (final s in SnippetsDao.cached) {
      entries.add(CommandPaletteEntry(
        label: s.name,
        subtitle: s.command,
        icon: Icons.bolt,
        group: UiText.t('快捷命令', 'Snippets'),
        keywords: [s.command],
        onRun: () => _executeSnippet(s),
      ));
    }

    // —— 工作流 ——
    for (final rb in BuiltinRunbookI18n.localizeAll(RunbooksDao.cached)) {
      entries.add(CommandPaletteEntry(
        // 面板左侧本来就是图标位，标签不再拼 emoji（否则一行两个图标）。
        label: rb.name,
        subtitle: rb.description,
        icon: materialIconForRunbookIcon(rb.icon),
        group: UiText.t('工作流', 'Runbooks'),
        keywords: [rb.content],
        onRun: () => _runRunbook(rb),
      ));
    }

    return entries;
  }

  /// 发送 Runbook（agent 类型）prompt 到 Agent 执行
  void _sendRunbookPrompt(Runbook rb) async {
    // 校验模型配置、连接状态，并显式 setExecutor
    if (!_checkAIModelConfigured()) {
      _showAIModelNotConfiguredHint();
      return;
    }
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab == null || !tab.isConnected) {
      final l10n = AppLocalizations.of(context)!;
      showTopSnackBar(
        context,
        SnackBar(
          content: Text(l10n.terminalConnectTerminalForRunbook),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    _autoScrollChat = true;
    // 本地终端用 localService，SSH 用 service
    final CommandExecutor? executor =
        tab.isLocal == true ? tab.localService : tab.service;
    ref
        .read(agentProvider.notifier)
        .setExecutor(executor, hostId: tab.hostId, tabId: tab.id);
    await ref.read(runbooksProvider.notifier).incrementRunCount(rb.id);
    await ref.read(agentProvider.notifier).startTask(rb.content);
  }

  /// 执行 Runbook（command 类型）：变量替换后直接在终端执行命令
  void _sendRunbookCommand(Runbook rb) async {
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab == null || !tab.isConnected) {
      final l10n = AppLocalizations.of(context)!;
      showTopSnackBar(
        context,
        SnackBar(
          content: Text(l10n.terminalConnectTerminalForCommand),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    // 处理变量替换
    final variables = rb.getAllVariables();
    final values = <String, String>{};
    if (variables.isNotEmpty) {
      final filled = await _showRunbookVariablesDialog(rb, variables);
      if (filled == null) return; // 用户取消
      values.addAll(filled);
      if (rb.hasUnfilledVariables(values)) {
        if (!mounted) return;
        final l10n = AppLocalizations.of(context)!;
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(l10n.terminalUnfilledVariables),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
    }
    final resolved = rb.resolveContent(values);
    // 直接写入终端执行
    if (tab.isLocal) {
      tab.localService?.writeToTerminal('$resolved\n');
    } else {
      tab.service?.writeToTerminal('$resolved\n');
    }
    await ref.read(runbooksProvider.notifier).incrementRunCount(rb.id);
  }

  /// Runbook 变量填写对话框，返回 null 表示用户取消
  Future<Map<String, String>?> _showRunbookVariablesDialog(
    Runbook rb,
    List<String> variables,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final controllers = {
      for (final v in variables) v: TextEditingController(),
    };
    final tc = ThemeColors.of(context);
    return showDialog<Map<String, String>>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(l10n.terminalFillVariables(rb.name),
            style: TextStyle(color: tc.textMain, fontSize: fBody)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (rb.description != null && rb.description!.isNotEmpty) ...[
                Text(
                  rb.description!,
                  style: TextStyle(color: tc.textSub, fontSize: fSmall),
                ),
                const SizedBox(height: pCompact),
              ],
              Text(l10n.terminalCommandTemplate,
                  style: TextStyle(color: tc.textSub, fontSize: fSmall)),
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(pSmall),
                decoration: BoxDecoration(
                  color: tc.terminalBg,
                  borderRadius: BorderRadius.circular(rSmall),
                  border: Border.all(color: tc.border),
                ),
                child: SelectableText(
                  rb.content,
                  style: TextStyle(
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontSize: fMono,
                    color: tc.terminalGreen,
                  ),
                ),
              ),
              const SizedBox(height: pCompact),
              ...variables.map(
                (v) => Padding(
                  padding: const EdgeInsets.only(bottom: pSmall),
                  child: TextField(
                    controller: controllers[v],
                    style: TextStyle(color: tc.textMain, fontSize: fBody),
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: '{{$v}}',
                      labelStyle: TextStyle(
                        color: tc.textSub,
                        fontSize: fSmall,
                        fontFamily: kMonoFontFamily,
                        fontFamilyFallback: kMonoFontFallback,
                      ),
                      filled: true,
                      fillColor: tc.card,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: pCompact,
                        vertical: pSmall,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(rInput),
                        borderSide: BorderSide(color: tc.border),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(rInput),
                        borderSide: BorderSide(color: tc.brand),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: Text(l10n.commonCancel),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(
                dialogCtx,
                {for (final v in variables) v: controllers[v]!.text.trim()},
              );
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: tc.brand,
              foregroundColor: tc.onAccent,
            ),
            child: Text(l10n.commonExecute),
          ),
        ],
      ),
    );
  }

  String _getInputHint(bool isConnected, bool isRunning, bool isOrchestrator,
      {bool connecting = false}) {
    final l10n = AppLocalizations.of(context)!;
    // O5: 运行中输入框保持可用，发送走补充指令（steering）
    if (isRunning) return UiText.t('补充指令…', 'Steering instructions…');
    if (connecting) return l10n.connecting;
    if (!isConnected) return l10n.terminalInputHintDisconnected;
    if (isOrchestrator) return l10n.terminalInputHintOrchestrator;
    return l10n.terminalInputHintDefault;
  }

  bool _checkAIModelConfigured() {
    try {
      return AIEndpointsDao.cached.any((e) => e.models.isNotEmpty);
    } catch (_) {
      return false;
    }
  }

  void _showAIModelNotConfiguredHint() {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    showTopSnackBar(
      context,
      SnackBar(
        content: Row(
          children: [
            Icon(Icons.warning_amber, color: tc.warn, size: 18),
            const SizedBox(width: 8),
            Text(l10n.pleaseConfigAIModel,
                style: const TextStyle(fontSize: fBody)),
          ],
        ),
        backgroundColor: tc.warn,
        action: SnackBarAction(
          label: l10n.terminalConfigure,
          textColor: tc.warn,
          onPressed: () =>
              _showNavDrawer(NavDrawer.sectionSettings, group: 'ai'),
        ),
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rMedium)),
      ),
    );
  }

  Widget _buildErrorBanner(String? error) {
    if (error == null) return const SizedBox.shrink();
    final tc = ThemeColors.of(context);
    return Container(
      padding: const EdgeInsets.all(6),
      margin: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: tc.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: tc.error.withValues(alpha: 0.15)),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, color: tc.error, size: 14),
          const SizedBox(width: 6),
          Expanded(
              child: Text(error,
                  style: TextStyle(color: tc.error, fontSize: fSmall),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis)),
        ],
      ),
    );
  }

  void _showAgentLogDialog(BuildContext context) {
    showDialog(context: context, builder: (context) => const AgentLogDialog());
  }

  /// 显示会话历史面板（侧边抽屉式）
  void _showSessionHistoryPanel(BuildContext context) {
    showDialog(
        context: context, builder: (context) => const SessionHistoryDialog());
  }

  /// 新建会话（不经过历史面板）
  Future<void> _startNewSession() async {
    await ref.read(agentProvider.notifier).newSession();
    if (!mounted) return;
    _showOperationMessage(AppLocalizations.of(context)!.terminalSessionCreated);
  }

  /// 执行快捷命令片段
  void _executeSnippet(CommandSnippet snippet) {
    final variables = snippet.getAllVariables();
    if (variables.isEmpty) {
      // 无变量，直接执行
      final tab = ref.read(tp.terminalProvider).activeTab;
      if (tab?.service != null) {
        tab!.service!.execute(snippet.command);
      }
      return;
    }
    // 有变量，弹出填写框
    final controllers = <String, TextEditingController>{};
    for (final v in variables) {
      controllers[v] = TextEditingController();
    }
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        title: Text(snippet.name, style: TextStyle(color: tc.textMain)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.snippetResolvedCommand(snippet.command),
                style: TextStyle(
                    color: tc.textSub,
                    fontSize: fSmall,
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback)),
            const SizedBox(height: 12),
            ...variables.map((v) => Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextField(
                    controller: controllers[v],
                    style: TextStyle(color: tc.textMain, fontSize: fBody),
                    decoration: InputDecoration(
                      labelText: '{{$v}}',
                      labelStyle: TextStyle(color: tc.textSub),
                      filled: true,
                      fillColor: tc.surface,
                    ),
                  ),
                )),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child:
                  Text(l10n.commonCancel, style: TextStyle(color: tc.textSub))),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              final resolved = snippet.resolveCommand(
                  controllers.map((k, c) => MapEntry(k, c.text)));
              final tab = ref.read(tp.terminalProvider).activeTab;
              if (tab?.service != null) {
                tab!.service!.execute(resolved);
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: tc.brand,
              foregroundColor: tc.onAccent,
            ),
            child: Text(l10n.commonExecute),
          ),
        ],
      ),
    );
  }

  /// 端口转发管理（仅 SSH 标签；本地终端无 SSH 连接可复用）
  void _showPortForwardDialog() {
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab == null) return;
    if (tab.isLocal) {
      _showOperationMessage(
          UiText.t('本地终端不支持端口转发', 'Port forwarding requires an SSH tab'),
          isError: true);
      return;
    }
    final service =
        _portForwardServices.putIfAbsent(tab.id, PortForwardService.new);
    showDialog<void>(
      context: context,
      builder: (_) => PortForwardDialog(
        service: service,
        client: () => tab.service?.client,
      ),
    );
  }

  /// 把 [AIModelConfig.reasoningLabel]（'Off'/'Low'/'Medium'/'High' 或自定义）
  /// 映射到当前语言；自定义档位原样返回，空值返回 null。
  static String? _localizedReasoningLabel(String? raw, AppLocalizations l10n) {
    final label = raw?.trim();
    if (label == null || label.isEmpty) return null;
    switch (label) {
      case 'Off':
        return l10n.terminalReasoningOff;
      case 'Low':
        return UiText.t('低', 'Low');
      case 'Medium':
        return UiText.t('中', 'Medium');
      case 'High':
        return UiText.t('高', 'High');
      default:
        return label;
    }
  }

  /// 命令历史面板：搜历史、填进命令行或直接执行。
  /// 写入走 `writeToTerminal`（与用户按键同一条编码队列），不是 execute，
  /// 这样填入后仍停在命令行等用户确认，非 UTF-8 主机也不会错位。
  /// [paneId] 非空且不是首屏时写入那一屏自己的会话。
  void _showCommandHistory({String? paneId}) {
    final tab = ref.read(tp.terminalProvider).activeTab;
    if (tab == null) return;
    final targetPane = paneId ?? tab.id;
    showDialog<void>(
      context: context,
      builder: (_) => CommandHistoryPanel(
        onInsert: (command, {required bool run}) {
          final text = run ? '$command\r' : command;
          if (targetPane != tab.id) {
            _paneSessionFor(targetPane)?.writeToTerminal(text);
          } else if (tab.isLocal) {
            tab.localService?.writeToTerminal(text);
          } else {
            tab.service?.writeToTerminal(text);
          }
        },
      ),
    );
  }
}

/// 内容分段：文本 or 代码块
class _ContentSegment {
  final String content;
  final bool isCodeBlock;

  /// 代码块语言标识（如 bash、text、python 等），非代码块时为 null
  final String? language;
  _ContentSegment(this.content, this.isCodeBlock, {this.language});
}

/// 手机端输入框底部的工具胶囊（[_AgentToolMenu]）：桌面端快捷工具栏整行撤掉，
/// 6 个动作（日志 / 历史 / 新建会话 / 联网搜索 / 运维模板 / 多机编排）折进这枚
/// 魔棒图标弹出的菜单里。
class _AgentToolMenu extends StatefulWidget {
  final ThemeColors tc;
  final bool webSearchOn;
  final bool orchestratorOn;
  final VoidCallback onWebSearch;
  final VoidCallback onOrchestrator;
  final VoidCallback onAgentLog;
  final VoidCallback onSessionHistory;
  final VoidCallback onNewSession;
  final VoidCallback onRunbook;

  const _AgentToolMenu({
    required this.tc,
    required this.webSearchOn,
    required this.orchestratorOn,
    required this.onWebSearch,
    required this.onOrchestrator,
    required this.onAgentLog,
    required this.onSessionHistory,
    required this.onNewSession,
    required this.onRunbook,
  });

  @override
  State<_AgentToolMenu> createState() => _AgentToolMenuState();
}

class _AgentToolMenuState extends State<_AgentToolMenu> {
  final _controller = MenuController();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tc = widget.tc;
    // 有开关处于开启态时整枚胶囊转成 warn 色，收起菜单也看得出「有东西开着」
    final anyOn = widget.webSearchOn || widget.orchestratorOn;
    final color = anyOn ? tc.warn : tc.textSub;

    Widget item({
      required IconData icon,
      required String label,
      required VoidCallback onTap,
      bool on = false,
      bool keepOpen = false,
    }) {
      return _clickable(
        onTap: () {
          if (!keepOpen) _controller.close();
          onTap();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Icon(icon, size: 15, color: on ? tc.warn : tc.textSub),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: on ? tc.warn : tc.textMain,
                    fontSize: fSmall,
                    fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              if (on)
                Icon(Icons.check, size: 15, color: tc.warn)
              else
                const SizedBox(width: 15),
            ],
          ),
        ),
      );
    }

    return MenuAnchor(
      controller: _controller,
      alignmentOffset: const Offset(0, -8),
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(tc.cardElevated),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        elevation: const WidgetStatePropertyAll(10),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rMedium),
            side: BorderSide(color: tc.border),
          ),
        ),
      ),
      menuChildren: [
        SizedBox(
          width: 236,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              item(
                icon: Icons.terminal_outlined,
                label: l10n.terminalAgentLog,
                onTap: widget.onAgentLog,
              ),
              item(
                icon: Icons.history_outlined,
                label: l10n.terminalSessionHistory,
                onTap: widget.onSessionHistory,
              ),
              item(
                icon: Icons.add_comment_outlined,
                label: l10n.sessionNew,
                onTap: widget.onNewSession,
              ),
              item(
                icon: Icons.travel_explore_rounded,
                label: UiText.t('联网搜索', 'Web search'),
                onTap: widget.onWebSearch,
                on: widget.webSearchOn,
                keepOpen: true,
              ),
              item(
                icon: Icons.bolt_outlined,
                label: l10n.terminalRunbookTemplates,
                onTap: widget.onRunbook,
              ),
              item(
                icon: Icons.hub_outlined,
                label: widget.orchestratorOn
                    ? l10n.orchExitMode
                    : l10n.orchEnterMode,
                onTap: widget.onOrchestrator,
                on: widget.orchestratorOn,
                keepOpen: true,
              ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ],
      builder: (context, controller, child) {
        return _clickable(
          onTap: () =>
              controller.isOpen ? controller.close() : controller.open(),
          borderRadius: BorderRadius.circular(rXSmall),
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(rXSmall),
              border: Border.all(color: color.withValues(alpha: 0.75)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.auto_fix_high_rounded, size: 13, color: color),
                if (anyOn) ...[
                  const SizedBox(width: 4),
                  Container(
                    width: 5,
                    height: 5,
                    decoration:
                        BoxDecoration(color: tc.warn, shape: BoxShape.circle),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Agent / 编排模式胶囊
/// 非编排模式：绿色 "Agent" 胶囊（不可点击）
/// 编排模式：橙色 "编排 · X/Y" 胶囊，hub 图标向外发射雷达波纹（象征中枢向多机广播指令）
class _ModeCapsule extends StatefulWidget {
  final bool isOrchestratorMode;
  final int connectedCount;
  final int totalHosts;
  final VoidCallback? onTap;

  const _ModeCapsule({
    required this.isOrchestratorMode,
    required this.connectedCount,
    required this.totalHosts,
    this.onTap,
  });

  @override
  State<_ModeCapsule> createState() => _ModeCapsuleState();
}

class _ModeCapsuleState extends State<_ModeCapsule>
    with SingleTickerProviderStateMixin {
  late AnimationController _radarController;

  @override
  void initState() {
    super.initState();
    _radarController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    );
    if (widget.isOrchestratorMode) {
      _radarController.repeat();
    }
  }

  @override
  void didUpdateWidget(_ModeCapsule oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isOrchestratorMode != oldWidget.isOrchestratorMode) {
      if (widget.isOrchestratorMode) {
        _radarController.repeat();
      } else {
        _radarController.stop();
        _radarController.reset();
      }
    }
  }

  @override
  void dispose() {
    _radarController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final isOrch = widget.isOrchestratorMode;
    // 编排态是必须被看见的模式（warn wash 底 + warn line 边 + warn 字）。
    // 普通 Agent 态只是一个静态标签（不可点），用中性色：透明底 + line 边 +
    // t2/t3 字 —— 之前给它品牌蓝底 + 蓝边 + 蓝字，和右侧发送键（真正的
    // 主操作）抢同一种蓝，工具栏整排又被六块 s4 方块压着，看着又重又散。
    // 底色/描边：Agent 态走 `.chip` 中性方角；编排态保留 warn 警示 chip。
    final accent = isOrch ? tc.warn : tc.textSub;
    final borderColor =
        isOrch ? tc.warn.withValues(alpha: 0.4) : tc.border;
    final fill = isOrch ? tc.warn.withValues(alpha: 0.10) : Colors.transparent;

    return _clickable(
      onTap: widget.onTap,
      borderRadius: BorderRadius.circular(rXSmall),
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(rXSmall),
          border: Border.all(color: borderColor),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // hub 图标 + 雷达波纹
            SizedBox(
              width: 14,
              height: 14,
              child: Stack(
                alignment: Alignment.center,
                clipBehavior: Clip.none,
                children: [
                  // 雷达波纹（仅编排模式显示）
                  if (isOrch)
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _RadarRipplePainter(
                          progress: _radarController,
                          color: accent,
                          rings: 2,
                        ),
                      ),
                    ),
                  // 图标本体
                  Icon(Icons.hub, size: 12, color: accent),
                ],
              ),
            ),
            const SizedBox(width: 5),
            Text(
              isOrch
                  ? l10n.terminalOrchestratorMode(
                      widget.connectedCount, widget.totalHosts)
                  : 'Agent',
              style: TextStyle(
                fontSize: fSmall,
                color: accent,
                fontWeight: FontWeight.w600,
                height: 1.0,
              ),
            ),
            if (isOrch) ...[
              const SizedBox(width: 3),
              Icon(Icons.arrow_drop_down,
                  size: 14, color: accent.withValues(alpha: 0.7)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 雷达波纹画笔：从图标中心向外扩散多个环形波纹，象征中枢向多机广播指令
class _RadarRipplePainter extends CustomPainter {
  final Animation<double> progress;
  final Color color;
  final int rings;

  _RadarRipplePainter({
    required this.progress,
    required this.color,
    this.rings = 2,
  }) : super(repaint: progress);

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    // 起始半径 = 图标边缘；最大半径 = 容器对角线（波纹会超出 SizedBox 边界，由 Clip.none 允许）
    final startRadius = size.width / 2;
    final maxRadius = size.width * 1.8;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;

    final baseProgress = progress.value;
    for (int i = 0; i < rings; i++) {
      // 每个环错开相位（i / rings）
      final phase = (baseProgress + i / rings) % 1.0;
      final radius = startRadius + (maxRadius - startRadius) * phase;
      // 淡出曲线：前 20% 淡入，后 80% 淡出
      final alpha =
          phase < 0.2 ? (phase / 0.2) * 0.5 : (1 - (phase - 0.2) / 0.8) * 0.5;
      paint.color = color.withValues(alpha: alpha.clamp(0.0, 0.5));
      canvas.drawCircle(center, radius, paint);
    }
  }

  @override
  bool shouldRepaint(_RadarRipplePainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.rings != rings;
}

/// 编排模式主机清单浮层（带分组筛选）
class _OrchestratorHostsSheet extends StatefulWidget {
  final ThemeColors tc;
  final List<HostConfig> allHosts;
  final Map<String, List<HostConfig>> grouped;
  final List<String> groupNames;
  final Set<String> connectedHostIds;
  final VoidCallback onExit;

  const _OrchestratorHostsSheet({
    required this.tc,
    required this.allHosts,
    required this.grouped,
    required this.groupNames,
    required this.connectedHostIds,
    required this.onExit,
  });

  @override
  State<_OrchestratorHostsSheet> createState() =>
      _OrchestratorHostsSheetState();
}

class _OrchestratorHostsSheetState extends State<_OrchestratorHostsSheet> {
  String? _selectedGroup; // null = 全部

  List<HostConfig> get _filteredHosts {
    if (_selectedGroup == null) return widget.allHosts;
    return widget.grouped[_selectedGroup] ?? [];
  }

  @override
  Widget build(BuildContext context) {
    final tc = widget.tc;
    final l10n = AppLocalizations.of(context)!;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 标题栏
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                Icon(Icons.hub, size: 16, color: tc.warn),
                const SizedBox(width: 8),
                Text(
                  l10n.terminalOrchestratorHostList,
                  style: TextStyle(
                    fontSize: fBody,
                    color: tc.textMain,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Text(
                  l10n.terminalOrchestratorConnected(
                      widget.connectedHostIds.length, widget.allHosts.length),
                  style: TextStyle(fontSize: fSmall, color: tc.textSub),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: tc.hairline),
          // 分组筛选 chip 行
          if (widget.groupNames.length > 1)
            SizedBox(
              height: 44,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                children: [
                  _buildGroupChip(tc, l10n.commonAll, _selectedGroup == null),
                  for (final g in widget.groupNames)
                    _buildGroupChip(tc, g, _selectedGroup == g),
                ],
              ),
            ),
          // 主机列表
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.4,
            ),
            child: widget.allHosts.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      l10n.terminalNoHostsSaved,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: tc.textMuted, fontSize: fBody),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: _filteredHosts.length,
                    itemBuilder: (_, i) {
                      final host = _filteredHosts[i];
                      final isConn = widget.connectedHostIds.contains(host.id);
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 2),
                        child: Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: isConn
                                    ? tc.agentGreen
                                    : tc.textMuted.withValues(alpha: 0.4),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        host.name,
                                        style: TextStyle(
                                          fontSize: fBody,
                                          color: tc.textMain,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 6, vertical: 1),
                                        decoration: BoxDecoration(
                                          color: tc.textMuted
                                              .withValues(alpha: 0.12),
                                          borderRadius:
                                              BorderRadius.circular(rSmall),
                                        ),
                                        child: Text(
                                          host.group,
                                          style: TextStyle(
                                              fontSize: fMicro,
                                              color: tc.textSub),
                                        ),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    '${host.host}:${host.port} · ${host.username}',
                                    style: TextStyle(
                                        fontSize: fMicro, color: tc.textSub),
                                  ),
                                ],
                              ),
                            ),
                            Text(
                              isConn
                                  ? l10n.terminalConnected
                                  : l10n.terminalStatusNotConnected,
                              style: TextStyle(
                                fontSize: fSmall,
                                color: isConn ? tc.agentGreen : tc.textMuted,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          Divider(height: 1, color: tc.hairline),
          // 底部操作栏
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: _clickable(
                    onTap: widget.onExit,
                    child: Container(
                      height: 36,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: tc.warn.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(rSmall),
                        border:
                            Border.all(color: tc.warn.withValues(alpha: 0.3)),
                      ),
                      child: Text(
                        l10n.terminalExitOrchestrator,
                        style: TextStyle(
                          fontSize: fBody,
                          color: tc.warn,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGroupChip(ThemeColors tc, String label, bool selected) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: GestureDetector(
        onTap: () => setState(() => _selectedGroup = selected ? null : label),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: selected
                ? tc.warn.withValues(alpha: 0.15)
                : tc.textMuted.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(rSmall),
            border: Border.all(
              color: selected ? tc.warn.withValues(alpha: 0.4) : tc.border,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: fSmall,
              color: selected ? tc.warn : tc.textSub,
              fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
            ),
          ),
        ),
      ),
    );
  }
}

class _AnswerCopyButton extends StatefulWidget {
  const _AnswerCopyButton({
    required this.text,
    required this.label,
    required this.doneLabel,
    required this.copiedLabel,
  });

  final String text;
  final String label;

  /// 复制成功后按钮自己显示的状态文案
  final String doneLabel;
  final String copiedLabel;

  @override
  State<_AnswerCopyButton> createState() => _AnswerCopyButtonState();
}

class _AnswerCopyButtonState extends State<_AnswerCopyButton> {
  bool _hover = false;
  bool _pressed = false;
  bool _copied = false;
  Timer? _doneTimer;

  void _copy() {
    Clipboard.setData(ClipboardData(text: widget.text));
    clearTopToast();
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(
          widget.copiedLabel,
          style: const TextStyle(fontSize: fSmall),
        ),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
      ),
    );
    // 按下态在手势竞争下不一定出现，按钮自己变成「已复制」才是确定的回执
    setState(() => _copied = true);
    _doneTimer?.cancel();
    _doneTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _doneTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final accent = _copied
        ? tc.ok
        : _pressed
            ? tc.brand
            : _hover
                ? tc.brand.withValues(alpha: 0.6)
                : tc.border;
    final foreground = _copied
        ? tc.ok
        : (_hover || _pressed)
            ? tc.brand
            : tc.textSub;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() {
        _hover = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _copy,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: _copied
                ? tc.ok.withValues(alpha: 0.12)
                : _pressed
                    ? tc.brand.withValues(alpha: 0.18)
                    : _hover
                        ? tc.brand.withValues(alpha: 0.07)
                        : Colors.transparent,
            borderRadius: BorderRadius.circular(rXSmall),
            // 静止时不画边框：它是回答末尾的一个动作入口，不该再起一个方块
            border: _copied || _hover || _pressed
                ? Border.all(color: accent)
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _copied ? Icons.check_rounded : Icons.copy_all_outlined,
                size: _copied ? 13 : 12,
                color: foreground,
              ),
              const SizedBox(width: 5),
              Text(
                _copied ? widget.doneLabel : widget.label,
                style: TextStyle(fontSize: fMicro, color: foreground),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 以 (text, isLight) 为 key 缓存 Markdown 子树的构建结果。
///
/// 流式刷新时，同一条消息里未变化的段落会反复经过父级 build；返回同一个
/// widget 实例可让 Element.updateChild 直接跳过整棵子树，避免重复 Markdown 解析。
class _CachedMarkdownText extends StatefulWidget {
  final String text;
  final bool isLight;
  final ThemeColors tc;
  final Widget Function(String text, ThemeColors tc) builder;

  const _CachedMarkdownText({
    required this.text,
    required this.isLight,
    required this.tc,
    required this.builder,
  });

  @override
  State<_CachedMarkdownText> createState() => _CachedMarkdownTextState();
}

class _CachedMarkdownTextState extends State<_CachedMarkdownText> {
  String? _cachedText;
  bool? _cachedIsLight;
  Widget? _cached;

  @override
  Widget build(BuildContext context) {
    if (_cached != null &&
        _cachedText == widget.text &&
        _cachedIsLight == widget.isLight) {
      return _cached!;
    }
    _cachedText = widget.text;
    _cachedIsLight = widget.isLight;
    _cached = widget.builder(widget.text, widget.tc);
    return _cached!;
  }
}
