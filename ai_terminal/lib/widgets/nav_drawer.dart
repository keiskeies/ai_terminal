import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_toast.dart';
import '../core/builtin_runbook_i18n.dart';
import '../core/constants.dart';
import '../core/settings_catalog.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/command_snippet.dart';
import '../models/host_config.dart';
import '../models/runbook.dart';
import '../pages/host_edit_page.dart';
import '../services/daos.dart';
import 'drawer_editors.dart';
import 'instrument.dart';
import 'runbook_icon.dart';
import 'settings_extras.dart';
import 'settings_inline_panel.dart';
import 'settings_row_card.dart';
import 'settings_search_field.dart';
import '../core/l10n_holder.dart';

/// 抽屉的「手机」断点：viewport 宽 < 640 视为手机，抽屉直接占满屏宽。
///
/// 这也是 `_IconBox` 触控尺寸的分档依据（WP5b）：宽度判定与尺寸判定必须
/// 用同一个断点，否则会出现「抽屉按手机铺满、按钮却还是桌面 30px」的错配。
const double kDrawerPhoneBreakpoint = 640;

/// 抽屉圆角图标按钮（`_IconBox`：返回 / 关闭 / 主机行编辑）的桌面边长。
/// 依据：设计稿 .drawer-close 30px；桌面保持紧凑密度，不随手机放大。
const double kDrawerIconBoxSizeDesktop = 30;

/// 抽屉圆角图标按钮的手机边长。依据：WP5b 手机最小触控目标 40dp。
const double kDrawerIconBoxSizeMobile = 40;

/// 抽屉分区标签高度。设计稿 .dkind：桌面 32px 紧凑密度（比顶栏 tab 矮一档）。
const double kDrawerTabHeight = 32;

/// 分区标签内边距（文字两侧的留白）。设计稿 .dkind padding 0 14。
const EdgeInsets kDrawerTabPadding = EdgeInsets.symmetric(horizontal: 12);

/// 列表行/卡片选中态左侧内嵌条宽度。设计稿 .lrowd.sel inset 2px。
const double kDrawerSelectedBarWidth = 2;

/// 卡片/行标题的投影字距。设计稿 .dr-head h3 / .tx b：-0.015em。
const double kDrawerCardTracking = kTrackingTitle;

/// 应用唯一的功能抽屉。
///
/// **一个抽屉，内部分层。** 五个分区（主机 / 快捷命令 / 工作流 / 审计 / 设置）
/// 共用这一个浮层：顶部一排分区标签随时切换，不再需要「关掉 → 开菜单 → 再开
/// 另一个抽屉」。进入编辑（新增主机、写快捷命令、改工作流）是在抽屉里再下钻
/// 一层，顶栏出现 **← 返回**，退回列表；✕ 才是关掉整个抽屉。
///
/// 抽屉里**不 push 任何页面、不弹任何对话框**：编辑表单就长在这里。这样终端
/// 视口尺寸一寸不变，手机端也不会出现「抽屉上又压一个全屏页」。
///
/// 宽度：窗口 < 640 视为手机，直接占满屏宽；桌面端 min(720, 62%)，宽屏够到
/// 720、窄屏给终端留够位置。所有分区同一个宽度 —— 之前设置 480、其它 360，
/// 切分区时抽屉会跟着变宽窄，很跳。
class NavDrawer extends StatefulWidget {
  const NavDrawer({
    super.key,
    required this.section,
    this.initialGroup,
    this.onOpenHost,
    this.onRunSnippet,
    this.onRunRunbook,
  });

  /// 打开时展示的分区，见 [kDrawerSections]。
  final String section;

  /// 打开时就展开的设置组（例如从配色浮层的「更多」进设置，直接摊开外观组）。
  final String? initialGroup;

  /// 这三个动作是**终端侧**的能力：点主机要在终端里开标签，执行命令要有当前
  /// 会话。聊天页这类没有终端上下文的地方不传它们 —— 抽屉就只剩查看和编辑，
  /// 而不是给一个点了没反应（或要你再去别处）的按钮。
  ///
  /// 点主机卡片：开标签并关闭抽屉。
  final void Function(HostConfig host)? onOpenHost;
  final void Function(CommandSnippet)? onRunSnippet;
  final void Function(Runbook runbook)? onRunRunbook;

  static const sectionHosts = 'hosts';
  static const sectionSnippets = 'snippets';
  static const sectionRunbooks = 'runbooks';
  static const sectionAudit = 'audit';
  static const sectionSettings = 'settings';

  static const kDrawerSections = [
    sectionHosts,
    sectionSnippets,
    sectionRunbooks,
    sectionAudit,
    sectionSettings,
  ];

  static const titles = <String, String>{
    sectionHosts: '主机管理',
    sectionSnippets: '快捷命令',
    sectionRunbooks: '运维工作流',
    sectionAudit: '审计日志',
    sectionSettings: '设置',
  };

  /// [titles] 的英文对照；其它语言回退英文。
  static const titlesEn = <String, String>{
    // en 必须与 ARB 中 (zh,en) 对的 en 完全一致，否则 UiText.t 查不到索引、
    // 非中文界面回退成英文（历史 bug：'Server inventory' 应写 'Hosts'）。
    sectionHosts: 'Hosts',
    sectionSnippets: 'Snippets',
    sectionRunbooks: 'Runbooks',
    sectionAudit: 'Audit log',
    sectionSettings: 'Settings',
  };

  /// 顶部分区标签的文字（比标题短，五个标签要挤在一行）。
  static const shortTitles = <String, String>{
    sectionHosts: '主机',
    sectionSnippets: '命令',
    sectionRunbooks: '工作流',
    sectionAudit: '审计',
    sectionSettings: '设置',
  };

  /// [shortTitles] 的英文对照。
  static const shortTitlesEn = <String, String>{
    sectionHosts: 'Hosts',
    sectionSnippets: 'Commands',
    sectionRunbooks: 'Runbooks',
    sectionAudit: 'Audit',
    sectionSettings: 'Settings',
  };

  /// 跟随界面语言的分区标题。
  ///
  /// 用访问器而不是直接读 [titles]：两个表都是 `const`，在表里写
  /// `UiText.t(...)` 会把文案冻在编译时语言上（切语言不刷新）。
  static String titleOf(String section) =>
      UiText.t(titles[section] ?? '功能', titlesEn[section] ?? 'Features');

  /// 跟随界面语言的分区短标签。
  static String shortTitleOf(String section) => UiText.t(
      shortTitles[section] ?? section, shortTitlesEn[section] ?? section);

  /// 设置搜索索引：组 id → 该组可被搜到的词。
  ///
  /// **数据源是 [SettingsEntry.keywords]**，这里只是由 [kSettingsEntries] 派生
  /// 的只读视图，保留旧名字避免破坏引用。新增设置选项时改 `SettingsEntry.keywords`
  /// 而不是这里 —— `settings_catalog_test.dart` 会断言每组关键词非空。
  ///
  /// 组标题、英文标题与 id 由 [filterSettingsEntries] 直接拼入，不在这里。
  static final Map<String, List<String>> kSettingsSearchIndex = {
    for (final e in kSettingsEntries) e.id: e.keywords,
  };

  /// 覆盖式弹出。蒙层走 InstrumentScrim 软蒙层（与设计稿 .dim-soft 同源），
  /// 点蒙层空白处即关。
  static Future<void> show(
    BuildContext context, {
    required String section,
    String? initialGroup,
    void Function(HostConfig host)? onOpenHost,
    void Function(CommandSnippet snippet)? onRunSnippet,
    void Function(Runbook runbook)? onRunRunbook,
  }) {
    final tc = ThemeColors.of(context);
    return showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: UiText.t('关闭抽屉', 'Close drawer'),
      // v4：蒙层底与扫描线由 page 里的 InstrumentScrim 绘制，路由 barrier
      // 只保留透明可点区域（与原先 barrierDismissible 行为一致）。
      barrierColor: tc.scrim.withValues(alpha: 0),
      transitionDuration: animNormal,
      pageBuilder: (routeContext, _, __) => Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => Navigator.of(routeContext).maybePop(),
            child: const InstrumentScrim(soft: true),
          ),
          NavDrawer(
            section: section,
            initialGroup: initialGroup,
            onOpenHost: onOpenHost,
            onRunSnippet: onRunSnippet,
            onRunRunbook: onRunRunbook,
          ),
        ],
      ),
      // 设计稿 @keyframes atdp-slide：右侧滑入 24px + 淡入
      transitionBuilder: (context, animation, _, child) {
        final curved =
            CurvedAnimation(parent: animation, curve: Curves.easeOut);
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0.06, 0),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  @override
  State<NavDrawer> createState() => _NavDrawerState();
}

/// 抽屉里的下钻类型：表单不是新页面，只是这一层的内容。
enum _FormKind { host, snippet, runbook }

class _Level {
  const _Level(this.section, {this.form, this.itemId});

  final String section;
  final _FormKind? form;
  final String? itemId;
}

class _NavDrawerState extends State<NavDrawer> {
  late final List<_Level> _stack = [_Level(widget.section)];
  final _search = TextEditingController();
  final _searchNode = FocusNode();
  final _closeNode = FocusNode();

  /// 展开详情的条目 id（快捷命令 / 工作流 / 设置共用一张折叠表）。
  final Set<String> _expanded = {};

  _Level get _level => _stack.last;
  bool get _canBack => _stack.length > 1;

  @override
  void initState() {
    super.initState();
    // 指定了初始组就先摊开（外观浮层的「更多」直接落到终端组）。
    final group = widget.initialGroup;
    if (group != null) _expanded.add(group);
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusForLevel());
  }

  void _focusForLevel() {
    if (_level.form == null && _level.section == NavDrawer.sectionHosts) {
      _searchNode.requestFocus();
    } else {
      _closeNode.requestFocus();
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _searchNode.dispose();
    _closeNode.dispose();
    super.dispose();
  }

  void _resetListState() {
    _expanded.clear();
    _searchExpanded.clear();
    _search.clear();
    // 「已修改」的展开状态跟着列表一起复位：换分区回来还停在「全展开」，
    // 首屏就被摘要吃掉了。
    _changedAll = false;
  }

  /// 顶部分区标签：平级切换，历史清空（标签不是下钻，不该积累返回层级）。
  void _selectSection(String section) {
    if (_level.section == section && _level.form == null) return;
    setState(() {
      _stack
        ..clear()
        ..add(_Level(section));
      _resetListState();
    });
    _focusForLevel();
  }

  void _openForm(_FormKind kind, {String? itemId}) {
    setState(() {
      _stack.add(_Level(_level.section, form: kind, itemId: itemId));
      _resetListState();
    });
    _focusForLevel();
  }

  void _back() {
    if (!_canBack) {
      _close();
      return;
    }
    setState(() {
      _stack.removeLast();
      _resetListState();
    });
    _focusForLevel();
  }

  void _close() => Navigator.of(context).pop();

  /// 表单保存成功：退回列表层，列表直接读 DAO 缓存，立即看到新条目。
  void _saved() => _back();

  /// 展开/收起某张卡。收起时只有「偏移被钳过」才修滚动，判据见
  /// [_anchorIfClamped]；展开只在下方长东西、不碰偏移，什么都不做。
  ///
  /// 列表是 setState 直出、高度突变（没有展开动画），且滚动偏移记的是文档
  /// 像素、不锚任何行 —— 这才是「收起后滚动乱跳」的根因。
  void _toggle(String id, GlobalKey cardKey) {
    final collapsing = _expanded.contains(id);
    final wasPixels = collapsing ? _pixelsOf(cardKey) : null;
    setState(() {
      if (collapsing) {
        _expanded.remove(id);
      } else {
        _expanded.add(id);
      }
    });
    if (collapsing) _anchorIfClamped(cardKey, wasPixels);
  }

  /// 收起「搜索自动展开」的那组。和 [_toggle] 分开写，是因为它翻的是
  /// [_searchExpanded] 而不是 [_expanded]。
  ///
  /// 交集情形：[_expanded] 优先于 [_searchExpanded]（`expanded` 是两者的并），
  /// 命中搜索又手动展开过的卡，光移除搜索集合**并不会真的收起** —— 高度没变、
  /// 偏移没动，[_anchorIfClamped] 的判据不成立，不会乱滚。
  void _collapseSearchHit(String id, GlobalKey cardKey) {
    final wasPixels = _pixelsOf(cardKey);
    setState(() => _searchExpanded.remove(id));
    _anchorIfClamped(cardKey, wasPixels);
  }

  double? _pixelsOf(GlobalKey cardKey) {
    final ctx = cardKey.currentContext;
    if (ctx == null) return null;
    return Scrollable.maybeOf(ctx)?.position.pixels;
  }

  /// 收起之后，只有滚动偏移被钳过才把这张卡钉回视口顶部附近。
  ///
  /// 先说清楚什么会跳、什么不会（偏移 = 文档像素、不锚行，收起删掉的面板高
  /// 记作 H）：收起必须点卡头，卡头因此必然在视口里，而面板长在卡头**下方**
  /// —— 所以被删掉的高度全在视口上沿以下，视口上方的内容文档位置一个字节都
  /// 不变。卡头纹丝不动，用户眼前的画面只可能因**一件事**跑掉：内容变矮 →
  /// `maxScrollExtent` 收缩 → 当前偏移被钳小，整屏连带下滑（判据
  /// `wasPixels - 当前偏移 > 0.5`，布局只会因钳位把偏移变小）。这正是报障的
  /// 「配置完收起，滚动跑到下面去了」。
  ///
  /// 钳过了就把卡钉到顶部附近（explicit 策略，无条件求目标），落点可预期，
  /// 而不是停在钳位随便给出的位置。诚实的边界：当这张卡下面的内容不足一屏时
  /// （在列表末尾收起就是这种），钉顶的目标本身也超出新上限，实际仍会落在
  /// 内容末尾附近 —— 列表比视口短时这是几何上无解的，不是这里能修的；真要
  /// 消除它得给列表加尾部垫高，属于另一个决定。
  ///
  /// 没钳过就**一行都不做**。之前无条件调 `ensureVisible` 的毛病就在这里：
  /// explicit 策略无条件 animateTo（scroll_position.dart
  /// `ScrollPositionAlignmentPolicy.explicit` 分支），画面毫无变化也把整列表
  /// 拖 180ms —— 修一个跳动换来另一个跳动。自带的 keepVisibleAtStart/AtEnd
  /// 同样不行：它们各管一头（前者只处理滚出上沿的，而收起时卡头必然在视口
  /// 里；后者会在卡本来可见时硬滚）。
  void _anchorIfClamped(GlobalKey cardKey, double? wasPixels) {
    if (wasPixels == null) return;
    // 下一帧再判：这一帧刚移除 detail，新高度和钳过的偏移都还没算出来。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final itemCtx = cardKey.currentContext;
      if (itemCtx == null) return;
      final position = Scrollable.maybeOf(itemCtx)?.position;
      if (position == null) return;
      if (wasPixels - position.pixels < 0.5) return; // 没钳 = 画面没动，别碰
      // alignment 留一点顶距：卡顶贴着视口上沿时，上沿那条 hairline 会压住
      // 圆角边框，看着像缺了一角。
      Scrollable.ensureVisible(itemCtx,
          duration: kAnchorScroll,
          curve: Curves.easeOut,
          alignment: kAnchorAlignment);
    });
  }

  /// 「已修改」跳转：用户主动点的「跳到这一组」，卡本来就可见也要拖到顶部，
  /// 位置才可预期。和收起锚定（[_anchorIfDisturbed]：搞乱了才滚）是两条路。
  void _anchorCard(GlobalKey cardKey) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final itemCtx = cardKey.currentContext;
      if (itemCtx == null) return;
      Scrollable.ensureVisible(itemCtx,
          duration: kAnchorScroll,
          curve: Curves.easeOut,
          alignment: kAnchorAlignment);
    });
  }

  static const kAnchorScroll = Duration(milliseconds: 180);
  static const double kAnchorAlignment = 0.04;

  String get _title {
    final form = _level.form;
    if (form == null) return NavDrawer.titleOf(_level.section);
    final editing = _level.itemId != null;
    return switch (form) {
      _FormKind.host =>
        editing ? UiText.t('编辑主机', 'Edit host') : UiText.t('新增主机', 'New host'),
      _FormKind.snippet => editing
          ? UiText.t('编辑快捷命令', 'Edit snippet')
          : UiText.t('新建快捷命令', 'New snippet'),
      _FormKind.runbook => editing
          ? UiText.t('编辑工作流', 'Edit runbook')
          : UiText.t('新建工作流', 'New runbook'),
    };
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Align(
        alignment: Alignment.centerRight,
        // showGeneralDialog 的 pageBuilder 不给 Material 祖先：TextField /
        // TextButton 会直接抛「No Material widget found」。透明 Material 只
        // 套在面板自身外侧 —— 套在 Align 外面会把点空白关闭的 barrier 挡住。
        child: Material(
          type: MaterialType.transparency,
          child: PopScope(
            // 手机返回键 / 手势：先退一层，退无可退才关抽屉。
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) _back();
            },
            child: Focus(
              // Esc：同返回键，先退层再关。
              autofocus: true,
              onKeyEvent: (node, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape) {
                  _back();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: LayoutBuilder(builder: (context, c) {
                final tc = ThemeColors.of(context);
                // 手机（窄于 640）直接占满屏宽：360 的侧栏在手机上既难打字又难滚。
                //
                // 桌面端 720 与屏宽 62% 取小：720 下 AI 端点那种「名称 + 状态 +
                // 编辑/删除」的行基本不截断，齐全之后切分区宽度也不再跳变。留
                // 62% 是因为抽屉是覆盖层，720 定宽在 1024 的窗口上会盖掉 70%，
                // 终端基本看不见了。抽屉不参与布局，终端尺寸本身不受影响。
                const maxW = 720.0;
                const maxRatio = 0.62;
                final width = c.maxWidth < kDrawerPhoneBreakpoint
                    ? c.maxWidth
                    : (c.maxWidth * maxRatio).clamp(0.0, maxW);
                return AnimatedContainer(
                  // 宽度变化有 animFast 过渡，避免跟随窗口缩放时硬跳。
                  duration: animFast,
                  curve: Curves.easeOut,
                  width: width,
                  height: c.maxHeight,
                  // 设计稿 .drawer：s1 底（tc.card）+ 左侧 1px 强描边，
                  // **无阴影**（v4 抽屉靠边线分层，不再用投影压终端）。
                  // 强描边只在抽屉是侧栏时成立：手机（< 640）抽屉占满屏宽、
                  // 左边就是屏幕边缘，这条 34% 白线会变成贴着屏边的一道杂线
                  // （真机实测像素 (95,98,97)），全宽时去掉。
                  decoration: BoxDecoration(
                    color: tc.card,
                    border: width < c.maxWidth
                        ? Border(left: BorderSide(color: tc.borderStrong))
                        : null,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _head(),
                      if (_level.form == null) _sectionTabs(),
                      Expanded(child: _body()),
                    ],
                  ),
                );
              }),
            ),
          ),
        ),
      ),
    );
  }

  Widget _head() {
    final tc = ThemeColors.of(context);
    // 手机端左右留白统一到 16，与正文（_list / _formBody 的 16）同列：
    // 原来标题 18、正文 16 差 2dp，真机实测标题墨迹 19.6dp、卡片边线 17.1dp。
    // 右侧关闭按钮不缩命中区（40dp），整组贴到屏边（右 0），图标墨迹
    // 自然落在 ~16dp 列上。
    final isPhone = MediaQuery.sizeOf(context).width < kDrawerPhoneBreakpoint;
    return Container(
      padding: EdgeInsets.fromLTRB(
          _canBack ? (isPhone ? 0 : 8) : (isPhone ? 16 : 18),
          14,
          isPhone ? 0 : 10,
          12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tc.hairline)),
      ),
      child: Row(
        children: [
          if (_canBack) ...[
            _IconBox(
              icon: Icons.arrow_back_rounded,
              tooltip: UiText.t('返回上一层', 'Back'),
              onTap: _back,
            ),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: Text(
              _title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              // 设计稿 .dr-head h3：加粗仪表标题 + 负字距（字号走 fTitle 一档）。
              style: TextStyle(
                fontSize: fTitle,
                fontWeight: FontWeight.w700,
                letterSpacing: fTitle * kTrackingDisplay,
                color: tc.textMain,
              ),
            ),
          ),
          const SizedBox(width: 8),
          _IconBox(
            node: _closeNode,
            icon: Icons.close_rounded,
            tooltip: UiText.t('关闭 (Esc)', 'Close (Esc)'),
            onTap: _close,
          ),
        ],
      ),
    );
  }

  /// 五个分区的平级切换。点一下就换内容，不关闭抽屉、不新开浮层。
  Widget _sectionTabs() {
    final tc = ThemeColors.of(context);
    // 手机端与正文同列（16）：选中标签的 s2 贴片左缘与下方搜索框/卡片对齐；
    // 10dp 以下未选中的标签透明底，文字再缩进标签内边距 12（设计稿 .dkind）。
    final isPhone = MediaQuery.sizeOf(context).width < kDrawerPhoneBreakpoint;
    final hPad = isPhone ? 16.0 : 18.0;
    return Container(
      padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tc.hairline)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final s in NavDrawer.kDrawerSections) ...[
              _tab(tc, s),
              const SizedBox(width: 6),
            ],
          ],
        ),
      ),
    );
  }

  /// 分区标签高度。比顶栏 tab（36）矮一档：抽屉顶部已经有一条
  /// 标题栏，标签只是平级切换，不抢视线。
  static const double _kSectionTabHeight = kDrawerTabHeight;

  /// 分区标签内边距（文字两侧的留白）。
  static const EdgeInsets _kSectionTabPadding = kDrawerTabPadding;

  Widget _tab(ThemeColors tc, String section) {
    final selected = _level.section == section;
    // v4 方角：分区标签从胶囊改为 rXSmall 贴片；选中态 = s2 底 + 底部
    // 2px 运行蓝指示条（与设计稿 .dkind.on border-bottom accent 一致），
    // 文字色保留一项强调。未选中透明底，hover 给 s4（tc.surface）。
    return _Hover(
      builder: (hovering) => _Tap(
        onTap: () => _selectSection(section),
        // 焦点环跟随标签的方角轮廓。
        borderRadius: BorderRadius.circular(rXSmall),
        child: Container(
          height: _kSectionTabHeight,
          padding: _kSectionTabPadding,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? tc.dataCard
                : (hovering ? tc.surface : Colors.transparent),
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border(
              bottom: BorderSide(
                color: selected ? tc.run : Colors.transparent,
                width: kDrawerSelectedBarWidth,
              ),
            ),
          ),
          child: Text(
            NavDrawer.shortTitleOf(section),
            style: TextStyle(
              fontSize: fSmall,
              color: selected ? tc.textMain : tc.textSub,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _body() {
    // 这一帧用到哪些卡片 key，边建边记，末尾据此回收（见 [_cardKeys]）。
    // 集中在 _body 而不是每个分区各清一次：五个分区迟早有人漏掉一处。
    final used = <String>{};
    _usedCardKeys = used;
    final body = _bodyContent();
    _usedCardKeys = null;
    _pruneCardKeys(used);
    return body;
  }

  Widget _bodyContent() {
    final tc = ThemeColors.of(context);
    final form = _level.form;
    if (form != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: _formBody(form),
      );
    }
    return switch (_level.section) {
      NavDrawer.sectionHosts => _hosts(tc),
      NavDrawer.sectionSnippets => _snippets(tc),
      NavDrawer.sectionRunbooks => _runbooks(tc),
      NavDrawer.sectionAudit => _audit(tc),
      _ => _settings(tc),
    };
  }

  Widget _formBody(_FormKind kind) {
    final id = _level.itemId;
    return switch (kind) {
      _FormKind.host => HostEditPage(
          hostId: id,
          embedded: true,
          onSaved: _saved,
          onCancel: _back,
        ),
      _FormKind.snippet => SnippetEditorForm(
          initial: id == null ? null : SnippetsDao.getCachedById(id),
          onCancel: _back,
          onSaved: (s) async {
            await SnippetsDao.upsert(s);
            _saved();
          },
        ),
      _FormKind.runbook => RunbookEditorForm(
          initial: id == null ? null : RunbooksDao.getCachedById(id),
          onCancel: _back,
          onSaved: (r) async {
            await RunbooksDao.upsert(r);
            _saved();
          },
        ),
    };
  }

  // ==================== 主机 ====================

  Widget _hosts(ThemeColors tc) {
    // 直接读 DAO 缓存：新增/编辑回来后 setState 就能刷出新列表，
    // 不依赖打开抽屉那一刻传进来的快照。
    final all = HostsDao.cached;
    final matched =
        _filter(all, (h) => '${h.name} ${h.host} ${h.username} ${h.group}');
    // 按 group 分组；LinkedHashMap 保留 DAO 原序
    final grouped = <String, List<HostConfig>>{};
    for (final h in matched) {
      grouped.putIfAbsent(h.group, () => []).add(h);
    }
    return _list([
      _buildSearchField(tc, UiText.t('搜索名称 / IP / 分组', 'Search name / IP / group')),
      const SizedBox(height: 10),
      _addRow(
          tc, UiText.t('新增主机', 'New host'), () => _openForm(_FormKind.host)),
      const SizedBox(height: 12),
      for (final e in grouped.entries) ...[
        _groupHead(tc, e.key, e.value.length, all.length),
        for (final h in e.value) _hostCard(tc, h),
      ],
      if (matched.isEmpty) _empty(tc, UiText.t('没有匹配的主机', 'No matching host')),
    ]);
  }

  Widget _hostCard(ThemeColors tc, HostConfig h) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: _Hover(
        builder: (hovering) => _Tap(
          onTap: () {
            _close();
            widget.onOpenHost?.call(h);
          },
          tooltip: L10n.str.ut_7c37c17c72(h.name),
          // 主机卡是 s2 级列表卡（设计稿 .lrowd），圆角 rXSmall，焦点环贴合。
          borderRadius: BorderRadius.circular(rXSmall),
          child: Container(
            padding: const EdgeInsets.fromLTRB(13, 10, 8, 10),
            decoration: BoxDecoration(
              // 常态 s1 卡 + 细边；悬停升到 s2（tc.dataCard）+ 强边。
              color: hovering ? tc.dataCard : tc.card,
              borderRadius: BorderRadius.circular(rXSmall),
              border: Border.all(
                  color: hovering ? tc.borderStrong : tc.border, width: 1),
            ),
            child: Row(
              children: [
                // 3px 语义色条（.host-card::before）：分组色优先，否则品牌蓝
                Container(
                  width: 3,
                  height: 30,
                  decoration: BoxDecoration(
                    color: _groupAccent(tc, h),
                    borderRadius: BorderRadius.circular(rXSmall),
                  ),
                ),
                const SizedBox(width: 10),
                _avatar(tc, h.name),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(h.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          // 设计稿 .lrowd .tx b：13/600。
                          style: TextStyle(
                              fontSize: fSmall,
                              fontWeight: FontWeight.w600,
                              color: tc.textMain)),
                      const SizedBox(height: 3),
                      Text('${h.host}:${h.port}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: fMicro,
                              fontFamily: kMonoFontFamily,
                              fontFamilyFallback: kMonoFontFallback,
                              color: tc.textMuted)),
                    ],
                  ),
                ),
                _IconBox(
                  icon: Icons.edit_outlined,
                  tooltip: UiText.t('编辑主机', 'Edit host'),
                  onTap: () => _openForm(_FormKind.host, itemId: h.id),
                ),
                const SizedBox(width: 2),
                Icon(Icons.chevron_right_rounded,
                    size: 14, color: tc.textMuted),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Color _groupAccent(ThemeColors tc, HostConfig h) {
    final parsed = _parseHex(h.tagColor ?? '');
    return parsed ?? tc.run;
  }

  Widget _avatar(ThemeColors tc, String name) {
    final parts =
        name.trim().split(RegExp(r'[\s\-_]')).where((p) => p.isNotEmpty);
    final initials = parts.isEmpty
        ? '?'
        : parts.take(2).map((p) => p[0].toUpperCase()).join();
    return Container(
      width: 30,
      height: 30,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        // 设计稿 .lrowd .ic：28~30px 方角 rXSmall、s2 底 + hairline。
        color: tc.dataCard,
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(color: tc.hairline),
      ),
      child: Text(initials,
          style: TextStyle(
              fontSize: fMicro,
              fontWeight: FontWeight.w500,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              color: tc.textBody)),
    );
  }

  // ==================== 快捷命令 ====================

  Widget _snippets(ThemeColors tc) {
    final matched =
        _filter(SnippetsDao.cached, (s) => '${s.name} ${s.command}');
    return _list([
      _buildSearchField(tc, UiText.t('搜索名称 / 命令', 'Search name / command')),
      const SizedBox(height: 10),
      _addRow(tc, UiText.t('新建快捷命令', 'New snippet'),
          () => _openForm(_FormKind.snippet)),
      const SizedBox(height: 12),
      for (final s in matched)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _RowCard(
            key: _cardKey(s.id),
            tc: tc,
            title: s.name,
            subtitle: s.command,
            expanded: _expanded.contains(s.id),
            onToggle: () => _toggle(s.id, _cardKey(s.id)),
            detail: [
              _monoBlock(tc, s.command),
              if (s.description != null && s.description!.isNotEmpty)
                _rowSub(tc, s.description!),
              _cardActions(tc, [
                // 没有终端上下文时不摆「执行」：点了没处可执行，等于骗一次点击。
                if (widget.onRunSnippet != null)
                  (
                    UiText.t('执行', 'Run'),
                    () {
                      _close();
                      widget.onRunSnippet!(s);
                    },
                    false
                  ),
                (
                  UiText.t('编辑', 'Edit'),
                  () => _openForm(_FormKind.snippet, itemId: s.id),
                  false
                ),
                // 手机端没有 /snippets 整页入口，删除必须能在抽屉里完成
                (
                  UiText.t('删除', 'Delete'),
                  () => _confirmDeleteSnippet(tc, s),
                  true
                ),
              ]),
            ],
          ),
        ),
      if (matched.isEmpty)
        _empty(tc, UiText.t('没有匹配的快捷命令', 'No matching snippet')),
    ]);
  }

  /// 删除前确认：与 /snippets 整页的长按删除同一语义
  void _confirmDeleteSnippet(ThemeColors tc, CommandSnippet s) {
    showDialog<void>(
      context: context,
      // v4：确认弹窗走 dialogTheme（s1 底 / rLarge / borderStrong / 无 elevation），
      // 蒙层与 utils/confirm_dialog.dart 同源（tc.scrim）。
      barrierColor: tc.scrim,
      builder: (dialogCtx) => AlertDialog(
        title: Text(L10n.str.snippetDeleteTitle,
            style: TextStyle(color: tc.textMain, fontSize: fBody)),
        content: Text(L10n.str.snippetDeleteConfirm(s.name),
            style: TextStyle(color: tc.textSub, fontSize: fSmall)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: Text(L10n.str.commonCancel,
                style: TextStyle(color: tc.textSub)),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.pop(dialogCtx);
              await SnippetsDao.delete(s.id);
              if (mounted) setState(() {});
            },
            // 破坏性确认：错误色实底 + onAccent 文字（与 .btnm.danger 同语义）。
            style: ElevatedButton.styleFrom(
              backgroundColor: tc.error,
              foregroundColor: tc.onAccent,
            ),
            child: Text(L10n.str.delete,
                style: const TextStyle(fontSize: fSmall)),
          ),
        ],
      ),
    );
  }

  // ==================== 工作流 ====================

  Widget _runbooks(ThemeColors tc) {
    final matched = _filter(BuiltinRunbookI18n.localizeAll(RunbooksDao.cached),
        (r) => '${r.name} ${r.description ?? ''}');
    return _list([
      _buildSearchField(tc, UiText.t('搜索名称 / 说明', 'Search name / description')),
      const SizedBox(height: 10),
      _addRow(tc, UiText.t('新建工作流', 'New runbook'),
          () => _openForm(_FormKind.runbook)),
      const SizedBox(height: 12),
      for (final rb in matched)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _RowCard(
            key: _cardKey(rb.id),
            tc: tc,
            // 图标不再拼进 title：title 只给搜索/无障碍读名称，图标由 leading 渲染
            // （旧 emoji 与 material:xxx 都经映射层转成 Material 图标）。
            leading: RunbookIcon(icon: rb.icon, size: 14, color: tc.textSub),
            title: rb.name,
            subtitle: rb.description ??
                (rb.type == RunbookType.agent
                    ? UiText.t('AI 执行', 'AI run')
                    : UiText.t('直接执行', 'Run directly')),
            expanded: _expanded.contains(rb.id),
            onToggle: () => _toggle(rb.id, _cardKey(rb.id)),
            detail: [
              _monoBlock(tc, rb.content),
              _rowSub(
                  tc,
                  '${L10n.str.ut_393e236ec2(rb.runCount)}'
                  '${rb.lastRunAt != null ? ' · ${UiText.t('最近', 'last')} ${_fmtLocal(rb.lastRunAt!)}' : ''}'),
              _cardActions(tc, [
                if (widget.onRunRunbook != null)
                  (
                    UiText.t('运行', 'Run'),
                    () {
                      _close();
                      widget.onRunRunbook!(rb);
                    },
                    false
                  ),
                (
                  UiText.t('编辑', 'Edit'),
                  () => _openForm(_FormKind.runbook, itemId: rb.id),
                  false
                ),
              ]),
            ],
          ),
        ),
      if (matched.isEmpty)
        _empty(tc, UiText.t('没有匹配的工作流', 'No matching runbook')),
    ]);
  }

  // ==================== 审计日志 ====================

  Widget _audit(ThemeColors tc) {
    final logs = AuditLogsDao.getCachedRecentLogs(limit: 60)
        .where((l) =>
            _query.isEmpty ||
            (l['command'] as String? ?? '').toLowerCase().contains(_query))
        .toList();
    final cardKeys = _auditCardKeys(logs);
    return _list([
      _buildSearchField(tc, UiText.t('搜索命令', 'Search commands')),
      const SizedBox(height: 10),
      _addRow(
        tc,
        L10n.str.ut_4dbb782799(logs.length),
        () => _exportAudit(logs),
        icon: Icons.copy_all_rounded,
      ),
      const SizedBox(height: 12),
      for (var i = 0; i < logs.length; i++)
        _auditRow(tc, logs[i], _cardKey(cardKeys[i])),
      if (logs.isEmpty) _empty(tc, UiText.t('还没有审计记录', 'No audit records yet')),
    ]);
  }

  /// 每条审计日志一个 GlobalKey。
  ///
  /// 用「内容 + 同内容出现次序」而不是行号：抽屉开着的时候终端里每执行一条命令
  /// 就会往列表顶部插一行，行号全体位移，按行号取的 key 会锚到隔壁那条卡上
  /// （AGENTS.md R3 说的「按位置而不是按身份找人」）。内容加次序既稳定又必然唯一
  /// —— GlobalKey 同树重复会直接断言崩。
  List<String> _auditCardKeys(List<Map<String, dynamic>> logs) {
    final seen = <String, int>{};
    final keys = <String>[];
    for (final l in logs) {
      final base = 'audit-card:${l['timestamp']}:${l['command']}';
      final n = seen.update(base, (v) => v + 1, ifAbsent: () => 0);
      keys.add(n == 0 ? base : '$base#$n');
    }
    return keys;
  }

  /// 导出 = 复制到剪贴板。原来这功能只在整页审计里，抽屉里点「走整页」才能用；
  /// 现在就地做完，不为一个复制动作跳走。
  void _exportAudit(List<Map<String, dynamic>> logs) {
    if (logs.isEmpty) {
      showTopSnackBar(
        context,
        SnackBar(content: Text(UiText.t('没有可复制的记录', 'Nothing to copy'))),
      );
      return;
    }
    final buffer = StringBuffer()
      ..writeln(UiText.t('AI Terminal 审计日志', 'AI Terminal audit log'))
      ..writeln(DateTime.now().toIso8601String())
      ..writeln('---');
    for (final log in logs) {
      buffer.writeln('[${log['timestamp']}] host=${log['hostId']} '
          'level=${log['safetyLevel']} executed=${log['executed']}');
      buffer.writeln('  cmd: ${log['command']}');
      final out = log['output'] as String?;
      if (out != null && out.isNotEmpty) buffer.writeln('  out: $out');
      buffer.writeln('');
    }
    Clipboard.setData(ClipboardData(text: buffer.toString()));
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(L10n.str.ut_afa890cf1c(logs.length)),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Widget _auditRow(
      ThemeColors tc, Map<String, dynamic> log, GlobalKey cardKey) {
    final blocked = (log['safetyLevel'] as String?) == 'blocked';
    // chip 说「放行」的门槛必须是这条记录真的执行过：执行前预写行、
    // 只读档被拒的 warn 命令都是 executed=false，此前只看 safetyLevel
    // 会出现列表写 Allowed、详情写「未执行」的自相矛盾
    final executed = log['executed'] as bool? ?? false;
    final ts = log['timestamp'] as String? ?? '';
    // 展开态按内容（时间+命令）记：与卡片在列表里的位置无关，新日志插到顶上
    // 也不会把已展开的条目错位到别的行。代价是两条完全同 ts 同 command 的日志
    // 会一起展开 —— 可接受，且这是既有行为。
    final id = 'audit:$ts:${log['command']}';
    final out = log['output'] as String? ?? '';
    final host = log['hostId'] as String? ?? '';
    // 审计表存的是 hostId（uuid），直接铺出来没人读得懂；按 id 换成主机名，
    // 查不到（主机已删）再退回原始 id。
    final hostLabel = host.isEmpty
        ? UiText.t('本机', 'This machine')
        : (HostsDao.getCachedById(host)?.name ?? host);
    final (chipText, chipFg, chipBg) = blocked
        ? (UiText.t('拦截', 'Blocked'), tc.error, tc.errorBg)
        : executed
            ? (UiText.t('放行', 'Allowed'), tc.ok, tc.okBg)
            : (UiText.t('未执行', 'Not run'), tc.warn, tc.warnBg);
    return _RowCard(
      key: cardKey,
      tc: tc,
      title: '${_hhmm(ts)}  ${log['command'] as String? ?? ''}',
      subtitle: '$hostLabel'
          '${out.isEmpty ? ' · ${UiText.t('无输出', 'no output')}' : ' · ${out.split('\n').first}'}',
      titleMono: true,
      trailing: _statusChip(tc, text: chipText, fg: chipFg, bg: chipBg),
      expanded: _expanded.contains(id),
      onToggle: () => _toggle(id, cardKey),
      detail: [
        _rowSub(
            tc,
            '$host · $ts'
            '\n${log['safetyLevel'] ?? ''} · '
            '${(log['executed'] as bool? ?? false) ? UiText.t('已执行', 'executed') : UiText.t('未执行', 'not run')}'),
        if (out.isNotEmpty) _monoBlock(tc, out),
        _cardActions(tc, [
          (
            UiText.t('复制这条', 'Copy this'),
            () {
              Clipboard.setData(ClipboardData(
                  text: '[$ts] host=$host cmd: ${log['command']}'
                      '${out.isEmpty ? '' : '\nout: $out'}'));
              showTopSnackBar(
                context,
                SnackBar(
                  content: Text(UiText.t('已复制', 'Copied')),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            },
            false
          ),
        ]),
      ],
    );
  }

  // ==================== 设置 ====================

  Widget _settings(ThemeColors tc) {
    final query = _query;
    final searching = query.isNotEmpty;
    // 与整页设置共用同一个过滤函数（settings_catalog.dart）。
    final matched = filterSettingsEntries(kSettingsEntries, query);
    final changed = searching ? const <_ChangedRow>[] : _changedSettings();

    return _list([
      // 设置是五个分区里唯一带「组里有几十个选项」的：不搜索就只能靠猜
      // 组名。其它四个分区早就有搜索框，这里补齐。
      _buildSearchField(tc, UiText.t('搜索设置项', 'Search settings')),
      const SizedBox(height: kSettingsGroupGap - kSettingsRowGap),

      // 搜索命中为 0 时给空态，而不是把八组全藏掉、屏幕一片空白。
      // 文案与整页设置共用 [SettingsSearchEmptyState]；不在这里指路 Ctrl+K：
      // 抽屉是独立 route，按键不会冒泡到页面级快捷键，用户照着按没反应，
      // 比不给提示更糟。改成告诉他能搜什么。
      if (searching && matched.isEmpty)
        SettingsSearchEmptyState(
          query: query,
          padding: const EdgeInsets.only(bottom: pStandard),
        ),

      // 「已修改」：只列偏离默认值的项。全默认时整块不渲染 —— 零占位，
      // 不给一个永远空着的区块。搜索时也不渲染（搜索已经把范围缩小了）。
      //
      // 超过 5 项就折叠：这一区是「扫一眼知道自己动过什么」，铺满一屏反而
      // 把八组挤出首屏。折叠时明确写出还剩几项 —— 静默截断会让人以为
      // 自己只改过前面这几条。
      if (changed.isNotEmpty) ...[
        SettingsSectionLabel(UiText.t('已修改', 'Changed')),
        // 传入已算好的 changed，别再让 _shownChanged 自己算一遍：它内部若
        // 重新调 _changedSettings()，每帧就白跑两次 DAO 缓存读取。
        for (final row in _shownChanged(changed)) _changedRow(tc, row),
        if (changed.length > kChangedPreview)
          _moreChangedRow(tc, changed.length),
        const SizedBox(height: kSettingsGroupGap - kSettingsRowGap),
      ],

      // 分组顺序和副标题读数都来自 kSettingsEntries；抽屉与整页设置同源。
      // 每组就地改（heavy: true，连本地文件授权都在），展开区里没有弹窗。
      for (final entry in matched) ...[
        SettingsRowCard(
          key: _cardKey(entry.id),
          title: entry.label,
          subtitle: entry.subtitle,
          // 展开态 = 手动展开 ∪ 本次搜索命中。两者分开是为了让搜索不污染手动
          // 状态（详见 _onSettingsQuery）；点击只翻手动那一半，于是搜索态下
          // 也能收起卡片 —— 此前写死 `searching || ...` 时点击毫无反馈。
          expanded: _expanded.contains(entry.id) ||
              _searchExpanded.contains(entry.id),
          onToggle: () {
            // 收起搜索自动展开的组：同步把它从 _searchExpanded 摘掉，
            // 否则并集又把它顶回来，点一下看着没反应。
            if (_searchExpanded.contains(entry.id)) {
              _collapseSearchHit(entry.id, _cardKey(entry.id));
            } else {
              _toggle(entry.id, _cardKey(entry.id));
            }
          },
          detail: [
            SettingsInlinePanel(
              settingsId: entry.id,
              heavy: true,
              onChanged: () => setState(() {}),
            ),
          ],
        ),
        const SizedBox(height: kSettingsRowGap),
      ],

      if (!searching) ...[
        const SizedBox(height: kSettingsGroupGap - kSettingsRowGap),
        // 这里没有「管理」区：主机 / 命令 / 工作流 / 审计就在顶部标签上，
        // 同一个入口在同一屏出现两次才是真的乱。台账在溢出菜单里；
        // 安全时段的菜单项直达设置安全组，不另设页面。
        SettingsSectionLabel(UiText.t('关于', 'About')),
        const SettingsAboutRows(),
      ],
    ]);
  }

  /// 搜索词变化时调用：重新计算「本次搜索要摊开哪些组」。
  ///
  /// **不写进 `_expanded`**：那是用户手动展开的状态，要跨搜索保留。混在
  /// 一起的话，搜过的每个组都会被记成「用户展开过」，清空搜索后首屏全是
  /// 展开的组，八组反而要滚着找 —— 搜索把布局搞乱了，这是倒退。
  void _onSettingsQuery() {
    _searchExpanded.clear();
    if (_query.isNotEmpty) {
      for (final entry in filterSettingsEntries(kSettingsEntries, _query)) {
        _searchExpanded.add(entry.id);
      }
    }
    setState(() {});
  }

  /// 搜索态下命中的组（与手动展开的 `_expanded` 分开维护）。
  final Set<String> _searchExpanded = {};

  /// 每张卡一个稳定的 GlobalKey，供锚定滚动：收起后把视口拉回卡头。
  ///
  /// 键随当前渲染过的条目累积，上限约等于各分区的条目数之和（设置 8 组 +
  /// 卡片锚定用的 GlobalKey，按卡片身份复用。
  ///
  /// 有界靠 [_pruneCardKeys]：每个分区 build 末尾把这一帧没用到的 key 丢掉。
  /// 光靠「id 集合本身就有限」是不成立的 —— 审计卡的 key 是按内容现造的，抽屉
  /// 开着时每执行一条命令就多一个，而 DAO 缓存只留最近几十条，加进来的比淘汰的
  /// 快，会一直涨。
  ///
  /// 审计卡的 key 用「audit-card:<内容>#<同内容次序>」而不是行号，保证同一列表
  /// 内必然唯一（GlobalKey 同树重复会直接断言崩）。两种 key 方案：内容 id
  /// （'audit:<ts>:<cmd>'）只进 [_expanded] 记展开态，卡片 key 只进这里。
  final Map<String, GlobalKey> _cardKeys = {};

  /// build 期间非 null，记下这一帧请求过的 key 身份（见 [_body]）。
  Set<String>? _usedCardKeys;

  GlobalKey _cardKey(String id) {
    _usedCardKeys?.add(id);
    return _cardKeys.putIfAbsent(id, GlobalKey.new);
  }

  /// 丢掉这一帧没渲染的卡对应的 key。每个分区的 [_list] 末尾调一次。
  void _pruneCardKeys(Iterable<String> used) {
    _cardKeys.removeWhere((id, _) => !used.contains(id));
  }

  /// 「已修改」折叠后显示的行数。
  static const kChangedPreview = 5;

  /// 全部展开「已修改」，与 [kChangedPreview] 一起决定显示几行。
  bool _changedAll = false;

  /// 「已修改」当前实际渲染的行（折叠时只给前 [kChangedPreview] 条）。
  List<_ChangedRow> _shownChanged(List<_ChangedRow> all) {
    if (_changedAll || all.length <= kChangedPreview) return all;
    return all.take(kChangedPreview).toList(growable: false);
  }

  /// 「还有 N 项」：点一下把剩下的摊开。
  Widget _moreChangedRow(ThemeColors tc, int total) {
    final rest = total - kChangedPreview;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: _Tap(
        onTap: () => setState(() => _changedAll = !_changedAll),
        borderRadius: BorderRadius.circular(rXSmall),
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.centerLeft,
          child: Text(
            _changedAll
                ? UiText.t('收起', 'Show less')
                : L10n.str.ut_63f8cd8765(rest),
            style: TextStyle(fontSize: fMicro, color: tc.run),
          ),
        ),
      ),
    );
  }


  /// 「已修改」的一行：左名称、右当前值，点一下跳到对应组。
  Widget _changedRow(ThemeColors tc, _ChangedRow row) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: _Tap(
        onTap: () {
          _expanded.add(row.groupId);
          setState(() {});
          // 用户主动点的「跳过去」：卡本来就可见也要拖到顶部，位置才可预期。
          // 这和收起锚定（_anchorIfMoved：真被挪走了才滚）是两条路。
          _anchorCard(_cardKey(row.groupId));
        },
        borderRadius: BorderRadius.circular(rXSmall),
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            // 设计稿 .changed-row：r2 + hairline + canvas 底（弱于卡片层级）。
            color: tc.inputFill,
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border.all(color: tc.hairline),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  row.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: fSmall, color: tc.textBody),
                ),
              ),
              const SizedBox(width: 10),
              Text(
                row.value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: fMicro,
                    color: tc.textMuted,
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontFeatures: kTabularFigures),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 与默认值不同的设置项。空列表 = 全默认 = 不渲染「已修改」区。
  ///
  /// 只列**能可靠判断默认值**的键。MCP 的全局开关存在 McpStore 里、默认又是
  /// 开启，混进来会让「已修改」在全新安装时报一条假记录 —— 宁可少列。
  List<_ChangedRow> _changedSettings() {
    final rows = <_ChangedRow>[];
    int i(String key, int fallback) =>
        (SettingsDao.getCached(key) as num?)?.toInt() ?? fallback;

    // 主题 / 配色 / 字号已移到顶栏外观浮层，不在设置里，也不在此列。
    // （它们不在设置里出现后，这里再列会变成「摘要里有、组里没有」的错位。）

    // 终端组：回滚缓冲
    final scrollback = i('terminalScrollback', 10000);
    if (scrollback != 10000) {
      final scrollLabel = switch (scrollback) {
        1000 => UiText.t('1 千行', '1k'),
        50000 => UiText.t('5 万行', '50k'),
        100000 => UiText.t('10 万行', '100k'),
        _ => '$scrollback',
      };
      rows.add(_ChangedRow(
          'terminal', UiText.t('回滚缓冲行数', 'Scrollback'), scrollLabel));
    }

    // 终端组：会话日志
    if (SettingsDao.getCached('sessionLogEnabled') == true) {
      rows.add(_ChangedRow('terminal', UiText.t('自动会话日志', 'Session log'),
          UiText.t('已开启', 'On')));
    }

    final steps = i('agentMaxSteps', 0);
    if (steps != 0) {
      rows.add(_ChangedRow('agent', UiText.t('最大执行步数', 'Max steps'), '$steps'));
    }

    final timeout = i('agentAiTimeoutSeconds', 120);
    if (timeout != 120) {
      rows.add(
          _ChangedRow('agent', UiText.t('单步响应超时', 'Timeout'), '${timeout}s'));
    }

    final multiplier =
        (SettingsDao.getCached('commandTimeoutMultiplier') as num?)?.toDouble();
    if (multiplier != null && multiplier != 1.0) {
      rows.add(_ChangedRow(
          'agent', UiText.t('命令超时倍数', 'Timeout x'), '${multiplier}x'));
    }

    if (SettingsDao.getCached('appLockEnabled', defaultValue: false) == true) {
      rows.add(_ChangedRow(
          'security', UiText.t('应用锁', 'App lock'), UiText.t('已开启', 'On')));
    }

    // 不在这里截断：显示几行由 _shownChanged 决定（折叠时在末尾给
    // 「还有 N 项」）。此处静默 take(6) 会让用户以为只改过这六条。
    return rows;
  }

  // ==================== 通用零件 ====================

  String get _query => _search.text.trim().toLowerCase();

  List<T> _filter<T>(List<T> items, String Function(T) text) {
    if (_query.isEmpty) return items;
    return items.where((e) => text(e).toLowerCase().contains(_query)).toList();
  }

  /// 列表统一留白。上下都比卡片自身的内边距再宽一档 —— 挤在一起时用户分不清
  /// 哪行属于哪张卡（尤其手机端，手指比鼠标粗）。
  Widget _list(List<Widget> children) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
        children: children,
      );

  /// 列表上方的主操作：新增主机 / 新建命令 / 新建工作流 / 复制日志。
  /// 高度 40，手机上够得着；不再用底部那行「走整页」小字。
  Widget _addRow(ThemeColors tc, String label, VoidCallback onTap,
      {IconData icon = Icons.add_rounded}) {
    return _Hover(
      builder: (hovering) => _Tap(
        onTap: onTap,
        borderRadius: BorderRadius.circular(rXSmall),
        child: Container(
          // 设计稿 .btnadd：高 36、r2、方角、细边（不再是圆角胶囊）。
          // 高度保持 40，满足手机触控目标 ≥40dp。
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: hovering ? tc.runBg : tc.card,
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border.all(color: hovering ? tc.run : tc.border),
          ),
          child: Row(
            children: [
              Icon(icon, size: 15, color: tc.run),
              const SizedBox(width: 8),
              Expanded(
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: fSmall,
                        fontWeight: FontWeight.w500,
                        color: tc.textBody)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 抽屉五分区共用的搜索框（与整页设置同一组件）。
  ///
  /// 设置分区命中即展开（_onSettingsQuery）；其余四个分区只要重绘过滤结果。
  /// 清空时只清查询词与搜索展开态，**不动 `_expanded`**：五个分区共用这个
  /// 搜索框，主机/命令分区清空搜索时不该顺手收掉用户已展开的详情。
  Widget _buildSearchField(ThemeColors tc, String hint) {
    return SettingsSearchField(
      controller: _search,
      focusNode: _searchNode,
      hint: hint,
      onChanged: (_) => _level.section == NavDrawer.sectionSettings
          ? _onSettingsQuery()
          : setState(() {}),
      onCleared: () => setState(() => _searchExpanded.clear()),
    );
  }

  Widget _cardActions(ThemeColors tc, List<(String, VoidCallback, bool)> actions) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          for (final (label, onTap, danger) in actions) ...[
            _MiniButton(tc: tc, label: label, onTap: onTap, danger: danger),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }


  /// 分组名的展示文案（'默认' → 当前语言的 Default）。
  String groupLabel(String group) => UiText.hostGroup(group);

  Widget _groupHead(ThemeColors tc, String label, int count, int total) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 8),
      child: Row(
        children: [
          // 设计稿 .grp：组名 mono 10.5 大写，字距 .06em，弱化读数色。
          Text(
            groupLabel(label).toUpperCase(),
            style: TextStyle(
              fontSize: fMicro,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              letterSpacing: fMicro * kTrackingLabel,
              color: tc.textSub,
            ),
          ),
          const SizedBox(width: 6),
          _countChip(tc, '$count'),
          const Spacer(),
          _countChip(tc, L10n.str.ut_2565b39f32(total)),
        ],
      ),
    );
  }

  Widget _countChip(ThemeColors tc, String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        // 设计稿 .badge：rXSmall 方角贴片 + mono 10。
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(color: tc.border),
      ),
      child: Text(text,
          style: TextStyle(
            fontSize: fMini,
            fontFamily: kMonoFontFamily,
            fontFamilyFallback: kMonoFontFallback,
            color: tc.textMuted,
            fontFeatures: kTabularFigures,
          )),
    );
  }

  Widget _statusChip(ThemeColors tc,
      {required String text, required Color fg, required Color bg}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        // 设计稿 .badge.state：rXSmall 方角状态贴片（旧版是 rFull 胶囊）。
        color: bg,
        borderRadius: BorderRadius.circular(rXSmall),
      ),
      child: Text(text,
          style: TextStyle(
              fontSize: fMicro, fontWeight: FontWeight.w600, color: fg)),
    );
  }

  Widget _monoBlock(ThemeColors tc, String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        // 设计稿 .diff/.kvbox：canvas 底 + 细线 rXSmall。
        color: tc.terminalBg,
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(color: tc.border),
      ),
      child: SelectableText(text,
          style: TextStyle(
              fontSize: fSmall,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              height: 1.5,
              color: tc.textBody)),
    );
  }

  Widget _rowSub(ThemeColors tc, String text) =>
      Text(text, style: TextStyle(fontSize: fSmall, color: tc.textSub));

  Widget _empty(ThemeColors tc, String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 22),
        child: Center(
            child: Text(text,
                style: TextStyle(fontSize: fSmall, color: tc.textMuted))),
      );
}

/// 折叠卡（设计稿 .rowcard）：标题行 + 展开后的详情区与动作按钮。
class _RowCard extends StatelessWidget {
  const _RowCard({
    super.key,
    required this.tc,
    required this.title,
    required this.subtitle,
    required this.expanded,
    required this.onToggle,
    required this.detail,
    this.trailing,
    this.titleMono = false,
    this.leading,
  });

  final ThemeColors tc;
  final String title;
  final String subtitle;
  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> detail;

  /// 标题行左侧的可选图标（例如工作流的 Material 图标）。以前工作流把 emoji
  /// 拼进 title 字符串，换成图标后 title 只留名称，搜索/无障碍文本也不带 emoji 前缀。
  final Widget? leading;

  /// 标题行右侧的小标记（例如审计的「拦截 / 放行」）。折叠着也要看得见 ——
  /// 这条是不是被拦掉的，是扫列表时最先要判断的事。
  final Widget? trailing;

  /// 标题是命令时用等宽字体 —— 命令里 `l`/`1`、`0`/`O` 要能分清。
  final bool titleMono;

  @override
  Widget build(BuildContext context) {
    return _Hover(
      builder: (hovering) => Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          // 设计稿 .acc：折叠卡是 canvas 底 + hairline 细边、rXSmall、无阴影；
          // 展开升到 s1（tc.card）+ 细线（.acc.open）。
          color: expanded ? tc.card : tc.inputFill,
          borderRadius: BorderRadius.circular(rXSmall),
          border: Border.all(
              color: expanded ? tc.border : tc.hairline, width: 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Tap(
              onTap: onToggle,
              borderRadius: BorderRadius.circular(rXSmall),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                color: hovering ? tc.dataCard : null,
                child: Row(
                  children: [
                    if (leading != null) ...[
                      leading!,
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: fSmall,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: fSmall * kDrawerCardTracking,
                                  fontFamily:
                                      titleMono ? kMonoFontFamily : null,
                                  fontFamilyFallback:
                                      titleMono ? kMonoFontFallback : null,
                                  color: tc.textMain)),
                          const SizedBox(height: 3),
                          Text(subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: fMicro, color: tc.textMuted)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (trailing != null) ...[
                      trailing!,
                      const SizedBox(width: 6),
                    ],
                    Icon(
                        expanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 15,
                        color: tc.textMuted),
                  ],
                ),
              ),
            ),
            if (expanded)
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: tc.hairline)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final (i, w) in detail.indexed) ...[
                      if (i > 0) const SizedBox(height: 8),
                      w,
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _MiniButton extends StatelessWidget {
  const _MiniButton(
      {required this.tc,
      required this.label,
      required this.onTap,
      this.danger = false});

  final ThemeColors tc;
  final String label;
  final VoidCallback onTap;

  /// 不可逆操作（删除）用警示色，和普通动作区分开
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final accent = danger ? tc.error : tc.run;
    final hoverBg = danger ? tc.errorBg : tc.runBg;
    return _Hover(
      builder: (hovering) => _Tap(
        onTap: onTap,
        borderRadius: BorderRadius.circular(rXSmall),
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: hovering ? hoverBg : null,
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border.all(color: accent),
          ),
          child: Text(label, style: TextStyle(fontSize: fSmall, color: accent)),
        ),
      ),
    );
  }
}

/// 圆角图标按钮（设计稿 .drawer-close）：桌面 30×30，手机 40×40（WP5b）。
///
/// 分档按 viewport 宽 < [kDrawerPhoneBreakpoint]，与抽屉「占满屏宽」的手机
/// 判定同一断点。用 [MediaQuery.sizeOf] 而不是抽屉自身的 LayoutBuilder 约束，
/// 是因为它也用在主机行里，那里没有 LayoutBuilder 的 `c.maxWidth` 可读。
class _IconBox extends StatelessWidget {
  const _IconBox({
    this.node,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final FocusNode? node;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final isPhone = MediaQuery.sizeOf(context).width < kDrawerPhoneBreakpoint;
    final size =
        isPhone ? kDrawerIconBoxSizeMobile : kDrawerIconBoxSizeDesktop;
    return _Hover(
      builder: (hovering) => _Tap(
        // 焦点节点直接挂在 _Tap 的 FAD 上，去掉内层 Focus —— 否则外层的
        // FAD 是焦点树里另一个节点，Tab 会在同一按钮上停两次。
        focusNode: node,
        borderRadius: BorderRadius.circular(rXSmall),
        onTap: onTap,
        tooltip: tooltip,
        child: Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            // 方角图标按钮：hover 给 s4 底色 + 细边（v4 无胶囊、无阴影）。
            color: hovering ? tc.surface : Colors.transparent,
            borderRadius: BorderRadius.circular(rXSmall),
            border: Border.all(
                color: hovering ? tc.border : Colors.transparent, width: 1),
          ),
          child: Icon(icon,
              size: 15, color: hovering ? tc.textMain : tc.textSub),
        ),
      ),
    );
  }
}

/// hover 态包装：抽屉是浮层，卡片自己画底色，不用 InkWell。
class _Hover extends StatefulWidget {
  const _Hover({required this.builder});

  final Widget Function(bool hovering) builder;

  @override
  State<_Hover> createState() => _HoverState();
}

class _HoverState extends State<_Hover> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: SystemMouseCursors.click,
      child: widget.builder(_hovering),
    );
  }
}

/// 指针 + 键盘双通道的可点击包装（WP5a）。
///
/// 旧实现是纯 [GestureDetector]：不在焦点树里，Tab 走不到，Enter/Space 也无法
/// 激活。现在外面套 [FocusableActionDetector]：
/// - 焦点环用 [DecoratedBox] 前景层自己画（2px 品牌青，见 [kFocusRingWidth]），
///   不用 InkWell —— 抽屉面板有不透明的 `cardElevated` 底色，Material ink 会被
///   它盖住；前景层则始终在内容之上。
/// - `onShowFocusHighlight` 只在键盘/读屏导航（FocusHighlightMode.traditional）
///   且聚焦时回调为 true，鼠标点击、触摸不会亮环（focus-visible 语义）。
/// - Enter / Space 由 WidgetsApp 默认快捷键映射成 ActivateIntent，这里用
///   [CallbackAction] 落在本节点的 [Actions] 上，只在焦点在此节点内时触发。
/// - 保留 [GestureDetector] 的 onTap，指针点击路径与改前一致。
class _Tap extends StatefulWidget {
  const _Tap({
    required this.onTap,
    required this.child,
    this.tooltip,
    this.focusNode,
    this.borderRadius = const BorderRadius.all(Radius.circular(rSmall)),
  });

  final VoidCallback onTap;
  final Widget child;
  final String? tooltip;

  /// 外部持有的焦点节点（如下钻/切分区后的落点）；为 null 时由 FAD 自建。
  final FocusNode? focusNode;

  /// 焦点环的圆角形状，必须与控件自身底色/描边的圆角一致（胶囊用 rFull、
  /// 主机卡用 rMedium、行/按钮用 rSmall），否则环会浮在形体外。
  final BorderRadiusGeometry borderRadius;

  @override
  State<_Tap> createState() => _TapState();
}

class _TapState extends State<_Tap> {
  bool _showFocusRing = false;

  void _onShowFocusHighlight(bool show) {
    // FAD 文档说明 unmount 时不会回调；这里仍做 mounted 防护，避免销毁态 setState。
    if (!mounted || _showFocusRing == show) return;
    setState(() => _showFocusRing = show);
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final w = FocusableActionDetector(
      focusNode: widget.focusNode,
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
    return widget.tooltip == null
        ? w
        : Tooltip(message: widget.tooltip!, child: w);
  }
}

/// 「已修改」摘要区的一行：哪一组、叫什么、现在是什么值。
class _ChangedRow {
  const _ChangedRow(this.groupId, this.label, this.value);

  final String groupId;
  final String label;
  final String value;
}

Color? _parseHex(String raw) {
  var s = raw.trim();
  if (!s.startsWith('#')) return null;
  s = s.substring(1);
  if (s.length == 6) s = 'FF$s';
  if (s.length != 8) return null;
  final v = int.tryParse(s, radix: 16);
  return v == null ? null : Color(v);
}

String _hhmm(String? raw) {
  if (raw == null || raw.isEmpty) return '--:--';
  final t = DateTime.tryParse(raw);
  if (t == null) return raw.length >= 5 ? raw.substring(0, 5) : raw;
  final local = t.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
}

String _fmtLocal(DateTime t) {
  final now = DateTime.now();
  final local = t.toLocal();
  final sameDay = local.year == now.year &&
      local.month == now.month &&
      local.day == now.day;
  final hm = '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
  return sameDay
      ? '${UiText.t('今天', 'Today')} $hm'
      : '${local.month}/${local.day} $hm';
}
