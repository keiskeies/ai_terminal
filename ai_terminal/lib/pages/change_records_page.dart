import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/constants.dart';
import '../core/ui_text.dart';
import '../core/theme_colors.dart';
import '../l10n/app_localizations.dart';
import '../models/change_record.dart';
import '../models/host_config.dart';
import '../providers/app_providers.dart';
import '../services/agent_logger.dart';
import '../services/agent_tool.dart';
import '../services/change_record_service.dart';
import '../services/daos.dart';
import '../services/tool_capabilities.dart';
import '../services/task_rollback.dart';
import '../services/command_executor.dart';
import '../providers/terminal_provider.dart' as tp;
import '../core/app_toast.dart';
import '../utils/risk_explainer.dart';
import '../widgets/instrument.dart';

/// 分节标题字号 19：v4 §5「分节标题 19/700/(-0.03em)」。
const double _kSectionTitleSize = 19.0;

/// 分节标题字距 -0.03em：19px 大字收紧，读作仪表题头而不是段落。
const double _kSectionTitleTracking = -0.03;

/// 搜索框高 34：v4 §5 搜索框口径（桌面；窄屏由 InstrumentField 切到 40 触控下限）。
const double _kSearchFieldHeight = 34.0;

/// 变更台账页面 — 展示修改性命令历史，支持回滚
class ChangeRecordsPage extends ConsumerStatefulWidget {
  final String? hostId;

  const ChangeRecordsPage({super.key, this.hostId});

  @override
  ConsumerState<ChangeRecordsPage> createState() => _ChangeRecordsPageState();
}

class _ChangeRecordsPageState extends ConsumerState<ChangeRecordsPage> {
  /// 单页渲染条数（design §6.4：一屏量级）。每页由 SQL LIMIT 直接取，
  /// 「加载更多」把可见条数加一页后重查，取代旧实现 200 条静默截断。
  static const int _pageSize = 100;

  /// 输出摘要最多展示 6 行（design §6.2 示例）；摘要本身已在写入时脱敏并
  /// 截断到尾部 400 字符，这里只控制详情里的展示高度。
  static const int _outputExcerptMaxLines = 6;

  /// 搜索输入防抖：停顿 250ms 再查库。
  ///
  /// 设计依据：每次击键都查库会触发一次 SQL LIKE 扫描 + 列表重建；250ms
  /// 足以把连续输入合并成一次查询，短于 150ms 几乎挡不住连续击键，长于
  /// 400ms 则停止输入后的反馈明显发钝。
  static const Duration _searchDebounceDuration = Duration(milliseconds: 250);

  /// 单主机明细：当前已取的筛选结果（SQL 分页，按时间倒序）
  List<ChangeRecord> _records = [];

  /// 全主机总览：按主机聚合的摘要（按最近变更倒序）
  List<HostChangeSummary> _hostSummaries = [];

  /// 当前筛选条件下的总条数（单主机 = 分页查询的 total；总览 = 各主机之和）
  int _total = 0;

  /// 本页记录所属会话的全部步骤（不受筛选/分页影响、旧→新执行序），
  /// 供任务头判定与任务级回滚使用
  Map<String, List<ChangeRecord>> _taskStepsByConv = const {};

  /// 当前筛选结果里每个会话最新的那条记录 id（conversationId → record.id）。
  /// build 时按 [_records] 的顺序预计算：结果已按时间倒序，首条即最新。
  /// 之前每张卡片调 `_records.where(convId)` 是 O(n²)，加载到几千条后每次
  /// setState 都会把整页重扫一遍。
  Map<String, String> _taskHeadsByConv = const {};

  /// 全部筛选条件（WP5 / design §6.4）：主机 / 类型 / 仅可撤销 / 仅回滚失败 / 关键字
  _RecordFilter _filter = const _RecordFilter();

  /// 当前已加载的条数上限（分页），每次「加载更多」加一页后重新查询
  int _visibleCount = _pageSize;

  /// 展开详情的记录 id 集合（WP1：按 record.id 存，不持久化；
  /// 列表滚动重建/刷新后不会串到别的记录上）
  final Set<String> _expandedIds = <String>{};

  bool _searching = false;

  /// 是否有查询在飞（空数据时显示居中菊花；翻页时页脚显示小菊花）
  bool _loading = true;

  /// 最近一次查询是否失败（失败时清空当前视图数据并显示重试态）
  bool _loadFailed = false;

  /// 查询序号：只有最新一次查询能落状态，过期响应一律丢弃
  /// （快速切换筛选 / 搜索时，后发先至的旧结果不能盖掉新结果）
  int _loadSeq = 0;

  Timer? _searchTimer;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  /// 页面默认筛选：从主机页进入时默认只看当前主机（保持原有行为）
  _RecordFilter get _defaultFilter => _RecordFilter(hostId: widget.hostId);

  /// 全主机总览（未指定主机）或单主机明细（指定主机）
  bool get _isHostOverview => _filter.hostId == null;

  /// 保留期导出提示：超期旧台账已导出至本地目录且用户尚未关闭时显示提示条
  bool get _showExportNotice {
    final path = ChangeRecordsDao.lastExportPath;
    return ChangeRecordsDao.exportNoticePending &&
        path != null &&
        path.isNotEmpty;
  }

  @override
  void initState() {
    super.initState();
    _filter = _defaultFilter;
    // initState 内不能做 InheritedWidget 依赖查找（取本地化文案），所以等首帧
    // 完成后再发起首次查询；初始 _loading=true，首帧直接显示居中菊花。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadRecords();
    });
  }

  @override
  void didUpdateWidget(covariant ChangeRecordsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hostId == widget.hostId) return;
    // GoRouter 在同一路由模式（/ledger/:hostId）下切换 hostId 会复用 State：
    // 若不重置，页面会停留在上一台主机的筛选与结果上。重置为该主机的默认
    // 筛选（清掉关键词/展开态/防抖计时器）并重新查询；本帧先显示加载态，
    // 帧后再发起查询（didUpdateWidget 阶段不直接 setState）。
    _searchTimer?.cancel();
    _searchTimer = null;
    if (_searchController.text.isNotEmpty) _searchController.clear();
    _filter = _defaultFilter;
    _expandedIds.clear();
    // 作废在飞查询并立刻清空旧视图数据：否则在新结果回来前会先闪显上一台
    // 主机的记录/总览（或旧响应落地覆盖新主机的加载态）。
    _loadSeq++;
    _records = const [];
    _hostSummaries = const [];
    _taskStepsByConv = const {};
    _taskHeadsByConv = const {};
    _total = 0;
    _searching = false;
    _visibleCount = _pageSize;
    _loading = true;
    _loadFailed = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadRecords();
    });
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// 发起一次台账查询（SQL 过滤/排序/分页）。
  ///
  /// [resetPage] 为 true（筛选 / 搜索条件变化）时回到第一页；回滚后的数据刷新
  /// 传 false，保留用户已点过「加载更多」的可见条数。
  void _loadRecords({bool resetPage = true}) {
    if (resetPage) _visibleCount = _pageSize;
    final seq = ++_loadSeq;
    final filter = _filter;
    unawaited(_fetch(filter, seq));
  }

  /// 异步取数并把结果落到状态里（带查询序号防竞态）
  Future<void> _fetch(_RecordFilter filter, int seq) async {
    if (!mounted) return;
    // await 之前把不依赖异步结果的上下文一次取好：await 之后 widget 可能已
    // 卸载或本地化切换，不能再碰 BuildContext。
    final hosts = ref.read(hostsProvider).valueOrNull;
    final hostNames = <String, String>{
      if (hosts != null)
        for (final h in hosts) h.id: h.name,
    };
    final l10n = AppLocalizations.of(context);
    final typeLabelOf =
        l10n == null ? null : (ChangeType type) => _typeLabelOf(l10n, type);
    final isOverview = filter.hostId == null;
    final limit = _visibleCount;

    setState(() {
      _loading = true;
      _loadFailed = false;
    });

    try {
      if (isOverview) {
        final summaries = await ChangeRecordService.hostSummaries(
          type: filter.type,
          onlyRollbackable: filter.onlyRollbackable,
          onlyRollbackFailed: filter.onlyRollbackFailed,
          keyword: filter.keyword,
          hostNames: hostNames,
          typeLabelOf: typeLabelOf,
        );
        if (!mounted || seq != _loadSeq) return;
        setState(() {
          _hostSummaries = summaries;
          _total = summaries.fold<int>(0, (sum, s) => sum + s.total);
          // 清空另一视图的旧数据，避免视图切换时串显
          _records = const [];
          _taskStepsByConv = const {};
          _taskHeadsByConv = const {};
          _expandedIds.removeWhere((_) => true);
          _loading = false;
        });
        return;
      }

      final page = await ChangeRecordService.query(
        hostId: filter.hostId,
        type: filter.type,
        onlyRollbackable: filter.onlyRollbackable,
        onlyRollbackFailed: filter.onlyRollbackFailed,
        keyword: filter.keyword,
        hostNames: hostNames,
        typeLabelOf: typeLabelOf,
        limit: limit,
        offset: 0,
      );
      if (!mounted || seq != _loadSeq) return;
      // 任务头与任务级回滚要整次任务的全部步骤：按本页命中的会话批量另取
      // （不受筛选/分页影响、按执行顺序），不能复用过滤后的列表。
      final convIds = <String>{
        for (final r in page.records)
          if (r.conversationId != null && r.conversationId!.isNotEmpty)
            r.conversationId!,
      };
      final steps = convIds.isEmpty
          ? const <String, List<ChangeRecord>>{}
          : await ChangeRecordService.getTaskStepsBatch(convIds);
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _records = page.records;
        _total = page.total;
        _taskStepsByConv = steps;
        _taskHeadsByConv = _computeTaskHeads(page.records);
        // 清空另一视图的旧数据，避免视图切换时串显
        _hostSummaries = const [];
        _loading = false;
        // 记录已不在当前结果里的展开态顺手清掉，避免集合无限增长
        final ids = page.records.map((r) => r.id).toSet();
        _expandedIds.removeWhere((id) => !ids.contains(id));
      });
    } catch (e) {
      // 过期查询的失败不打扰用户：新查询会负责收尾状态
      if (seq != _loadSeq) return;
      agentLogger.warn('ChangeRecord',
          '台账查询失败(hostId=${filter.hostId}, overview=$isOverview, err=$e)');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
        // 失败不留半截数据：清空当前视图，避免旧筛选结果冒充新结果
        if (isOverview) {
          _hostSummaries = const [];
        } else {
          _records = const [];
          _taskStepsByConv = const {};
          _taskHeadsByConv = const {};
        }
        _total = 0;
      });
    }
  }

  /// 应用新的筛选条件：同步搜索框文本、重置分页并重新查询（design §6.4）
  void _applyFilter(_RecordFilter next) {
    // 待触发的防抖输入基于旧筛选：不取消会在条件变化后把新条件盖回去
    _searchTimer?.cancel();
    _searchTimer = null;
    if (next.keyword != _filter.keyword &&
        _searchController.text != next.keyword) {
      _searchController.text = next.keyword;
    }
    _filter = next;
    _loadRecords();
  }

  void _enterSearch() {
    setState(() => _searching = true);
  }

  /// 退出搜索：清空输入框、重置 keyword 并回到未搜索的列表（design §6.4）
  void _exitSearch() {
    _searchTimer?.cancel();
    _searchTimer = null;
    _searchFocus.unfocus();
    _searchController.clear();
    setState(() => _searching = false);
    if (_filter.keyword.isNotEmpty) {
      _applyFilter(_filter.withoutKeyword());
    }
  }

  /// 输入防抖：先刷新让清除按钮即时出现，停顿 [_searchDebounceDuration]
  /// 后再把关键字落到筛选并查库
  void _onSearchChanged(String value) {
    if (value == _filter.keyword) return;
    setState(() {});
    _searchTimer?.cancel();
    _searchTimer = Timer(_searchDebounceDuration, () {
      if (!mounted || value == _filter.keyword) return;
      _applyFilter(_filter.withKeyword(value));
    });
  }

  Color _typeColor(ChangeType type) {
    final tc = ThemeColors.of(context);
    // 统一走设计 token：ok / warn / error 表语义，brand（青）和 gold（金）
    // 表中性分类。原来这套是 cKleinBlue / cChineseRed / cLimeGreen /
    // cHermesOrange / cViolet 五个旧色，和石墨青配色阶梯完全不同一套语言。
    switch (type) {
      case ChangeType.install:
        return tc.ok;
      case ChangeType.uninstall:
        return tc.error;
      case ChangeType.startService:
        return tc.ok;
      case ChangeType.stopService:
        return tc.warn;
      case ChangeType.restartService:
        return tc.warn;
      case ChangeType.permission:
        return tc.gold;
      case ChangeType.fileOperation:
        return tc.run;
      case ChangeType.modifyConfig:
        return tc.gold;
      case ChangeType.other:
        return tc.textSub;
    }
  }

  IconData _typeIcon(ChangeType type) {
    switch (type) {
      case ChangeType.install:
        return Icons.download;
      case ChangeType.uninstall:
        return Icons.delete_outline;
      case ChangeType.startService:
        return Icons.play_arrow;
      case ChangeType.stopService:
        return Icons.stop;
      case ChangeType.restartService:
        return Icons.refresh;
      case ChangeType.permission:
        return Icons.lock;
      case ChangeType.fileOperation:
        return Icons.file_copy_outlined;
      case ChangeType.modifyConfig:
        return Icons.settings;
      case ChangeType.other:
        return Icons.history;
    }
  }

  String _typeLabel(ChangeType type) => _typeLabelOf(AppLocalizations.of(context)!, type);

  String _typeLabelOf(AppLocalizations l10n, ChangeType type) {
    switch (type) {
      case ChangeType.install:
        return l10n.changeRecordTypeInstall;
      case ChangeType.uninstall:
        return l10n.changeRecordTypeUninstall;
      case ChangeType.startService:
        return l10n.changeRecordTypeStartService;
      case ChangeType.stopService:
        return l10n.changeRecordTypeStopService;
      case ChangeType.restartService:
        return l10n.changeRecordTypeRestartService;
      case ChangeType.permission:
        return l10n.changeRecordTypePermission;
      case ChangeType.fileOperation:
        return l10n.changeRecordTypeFileOperation;
      case ChangeType.modifyConfig:
        return l10n.changeRecordTypeModifyConfig;
      case ChangeType.other:
        return l10n.changeRecordTypeOther;
    }
  }

  String _formatTime(DateTime dt) {
    return '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
  }

  /// 回滚记录用的短时间格式：MM/DD HH:mm（design §6.2 示例「12/19 10:03」）
  String _formatShortTime(DateTime dt) {
    return '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  /// 耗时格式化：不足 1 秒显示 Nms，否则保留 1 位小数秒（如 1.2s）
  String _formatDurationMs(int ms) {
    final v = ms < 0 ? 0 : ms;
    if (v < 1000) return '${v}ms';
    return '${(v / 1000).toStringAsFixed(1)}s';
  }

  TextStyle _monoStyle(Color color, {double size = fSmall}) => TextStyle(
        fontFamily: kMonoFontFamily,
        fontFamilyFallback: kMonoFontFallback,
        fontFeatures: kTabularFigures,
        fontSize: size,
        color: color,
        height: 1.4,
      );

  /// 页面只做拼装：影响 / 原因 / 可逆性 / 还原提示全部来自 [RiskExplainer]
  /// （design §2 原则 6，禁止在页面复制文案表）。
  ///
  /// 能力矩阵只在工具类来源时从注册表取（与引擎同源）；命令类来源不取。
  /// 取不到时 caps 为 null，只是不显示可逆性等级，不影响其他内容。
  RiskExplanation _explain(ChangeRecord record) {
    final caps = ChangeRecordSource.isToolSource(record.source)
        ? AgentToolRegistry.capabilitiesFor(record.source)
        : null;
    return RiskExplainer.explainRecord(record, caps: caps);
  }

  /// 去掉工具还原提示开头的「还原：/Restore: 」（design §4.4 / §6.2），
  /// 让句子直接接在「回滚方式」段落里；正文（如「生成的备份可在改动记录放回原路径」）保持原文。
  String _stripRestorePrefix(String hint) {
    return hint.replaceFirst(RegExp(r'^\s*(还原|Restore)\s*[:：]\s*'), '').trim();
  }

  void _confirmRollback(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final host = ref.read(hostsProvider.notifier).getHostById(record.hostId);
    final hostName = host?.name ?? record.hostId;
    // 本机文件还原没有 shell 回滚命令：照远程分支渲染会出现"在服务器 local 上
    // 执行"加一个空命令框，用户看不出将要发生什么。
    final isLocalRestore = record.isLocalFileRestore;
    // §6.3：确认框复用台账同一份解释（影响说明 + 上次失败原因）
    final explanation = _explain(record);
    final lastError = record.rollbackError?.trim();

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(l10n.changeRecordConfirmRollback,
            style: TextStyle(
                color: tc.textMain,
                fontSize: fBody,
                fontWeight: FontWeight.w600)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  isLocalRestore
                      ? l10n.changeRecordRestoreLocalFile
                      : l10n.changeRecordRollbackOnHost(hostName),
                  style: TextStyle(color: tc.textSub, fontSize: fSmall)),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: tc.bg,
                  borderRadius: BorderRadius.circular(rXSmall),
                ),
                child: SelectableText(
                  isLocalRestore
                      ? record.rollbackHint
                      : (record.rollbackCommand ?? ''),
                  style: TextStyle(
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontFeatures: kTabularFigures,
                    fontSize: fMono,
                    color: tc.terminalGreen,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(l10n.changeRecordOriginalCommand(record.command),
                  style: TextStyle(color: tc.textMuted, fontSize: fMicro),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis),
              const SizedBox(height: 6),
              // §6.3：影响说明与台账详情同源（RiskExplainer.explainRecord）
              Text(explanation.impact,
                  style: TextStyle(
                      color: tc.textSub, fontSize: fSmall, height: 1.4)),
              if (record.effectiveRollbackStatus ==
                      ChangeRollbackStatus.failed &&
                  lastError != null &&
                  lastError.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    UiText.form('上次失败原因：{lastError}', 'Last failure: {lastError}', {'lastError': lastError}),
                    style: TextStyle(
                        color: tc.textSub, fontSize: fSmall, height: 1.4),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel, style: TextStyle(color: tc.textSub)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: tc.warn,
              foregroundColor: tc.onAccent,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _executeRollback(record);
            },
            child: Text(l10n.changeRecordConfirmRollback),
          ),
        ],
      ),
    );
  }

  Future<void> _executeRollback(ChangeRecord record) async {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    if (!record.isRollbackable) {
      showTopSnackBar(
        context,
        SnackBar(
            content: Text(l10n.changeRecordNotRollbackable),
            behavior: SnackBarBehavior.floating),
      );
      return;
    }

    // 本机文件还原不经过 executor，不需要主机在线
    final isLocalRestore = record.isLocalFileRestore;
    CommandExecutor? executor;
    if (!isLocalRestore) {
      // 查找该主机的 SSHService
      final tabs = ref.read(tp.terminalProvider).tabs;
      tp.TerminalTab? targetTab;
      for (final tab in tabs) {
        if (tab.hostId == record.hostId && tab.isConnected) {
          targetTab = tab;
          break;
        }
      }

      if (targetTab == null || targetTab.service == null) {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(l10n.changeRecordHostNotConnected(record.hostId)),
            backgroundColor: tc.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      executor = targetTab.service!;
    }

    showTopSnackBar(
      context,
      SnackBar(
        content: Text(l10n.changeRecordRollingBack(record.rollbackHint)),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );

    try {
      final result = await ChangeRecordService.executeRollback(
        record,
        executor,
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      if (result == null) {
        showTopSnackBar(
          context,
          SnackBar(
              content: Text(l10n.changeRecordRollbackFailedNoExec),
              backgroundColor: tc.error,
              behavior: SnackBarBehavior.floating),
        );
        return;
      }
      if (result.success) {
        showTopSnackBar(
          context,
          SnackBar(
            content:
                Text(l10n.changeRecordRollbackSuccess(record.rollbackHint)),
            backgroundColor: tc.ok,
            behavior: SnackBarBehavior.floating,
          ),
        );
        // 回滚后刷新状态徽标：保持当前可见条数，不把用户翻到的页打回第一页
        _loadRecords(resetPage: false);
      } else {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(l10n.changeRecordRollbackFailed(result.stderr)),
            backgroundColor: tc.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
        // executeRollback 已把 failed 落账：立即刷新，徽标与底部失败原因同步出现
        _loadRecords(resetPage: false);
      }
    } catch (e) {
      if (!mounted) return;
      showTopSnackBar(
        context,
        SnackBar(
          content: Text(l10n.changeRecordRollbackError(e.toString())),
          backgroundColor: tc.error,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// 任务级回滚（§7）：把"一次任务"的所有变更逆序撤销。
  ///
  /// 为什么不复用 [_executeRollback] 循环调用：单条回滚只管"这一步能不能撤"，
  /// 而任务回滚要保证**顺序**（逆序）、**前置校验**（用户手工改过的跳过）、
  /// **失败即停**（不硬滚）—— 这些是流程约束，散在 UI 循环里必然漏。
  Future<void> _executeTaskRollback(
      List<ChangeRecord> inExecutionOrder, String taskId) async {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);

    final task = TaskRollback(
      taskId: taskId,
      changes: inExecutionOrder,
      executorResolver: (hostId) async {
        final tabs = ref.read(tp.terminalProvider).tabs;
        for (final tab in tabs) {
          if (tab.hostId == hostId && tab.isConnected && tab.service != null) {
            return tab.service;
          }
        }
        return null;
      },
      // 状态探测用默认实现：本机文件比 mtime，远端如实报 unknown
    );

    showTopSnackBar(context,
      SnackBar(
        content: Text(UiText.t('正在逆序回滚本任务的变更…', 'Rolling back this task in reverse order…')),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );

    TaskRollbackReport report;
    try {
      report = await task.execute();
    } catch (e) {
      if (!mounted) return;
      showTopSnackBar(context,
        SnackBar(
          content: Text(l10n.changeRecordRollbackError(e.toString())),
          backgroundColor: tc.error,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    // WP2（design §4.3）：把任务回滚报告里每条记录的结果写回台账 ——
    // success / failed(带原因) / skipped* / notProcessed 都落库，重启后仍在。
    // 写账失败不改变已发生的回滚结果：只告警，继续按报告做 snackbar 分账。
    try {
      await ChangeRecordService.applyOutcomes(report.outcomes);
    } catch (e) {
      agentLogger.warn('ChangeRecord',
          '任务回滚结果写回失败(忽略): taskId=$taskId, err=$e');
    }
    if (!mounted) return;

    _loadRecords(resetPage: false);

    // 报告必须分账：回滚了几步、跳过几步（为什么）、还剩几步。
    // 把它们压成一句"回滚成功"会在"跳过 3 步"时变成假消息。
    final parts = <String>[];
    if (report.reverted > 0) {
      parts.add(UiText.form('已回滚 {reverted} 步', '{reverted} step(s) reverted', {'reverted': report.reverted}));
    }
    if (report.skippedIrreversible > 0) {
      parts.add(UiText.form('{skippedIrreversible} 步不可逆已跳过', '{skippedIrreversible} irreversible step(s) skipped', {'skippedIrreversible': report.skippedIrreversible}));
    }
    if (report.skippedUserModified > 0) {
      parts.add(UiText.form('{skippedUserModified} 步已被你手工改过，未覆盖', '{skippedUserModified} step(s) edited by you; left untouched', {'skippedUserModified': report.skippedUserModified}));
    }
    if (report.skippedAlreadyRolledBack > 0) {
      parts.add(UiText.form('{skippedAlreadyRolledBack} 步此前已回滚', '{skippedAlreadyRolledBack} already rolled back', {'skippedAlreadyRolledBack': report.skippedAlreadyRolledBack}));
    }
    // 远端文件、已消失的目标都只能"按记录内容回滚"，没法先核验当前状态。
    // 报告里算了这一笔就必须说出来 —— 否则等于替一个不确定的前提背书。
    if (report.unverified > 0) {
      parts.add(UiText.form('{unverified} 步未能核验当前状态（按记录直接回滚）', '{unverified} step(s) rolled back without verifying current state', {'unverified': report.unverified}));
    }
    if (report.remaining > 0) {
      parts.add(UiText.form('{remaining} 步未处理', '{remaining} step(s) not processed', {'remaining': report.remaining}));
    }
    final summary = parts.isEmpty
        ? UiText.t('没有可回滚的变更', 'Nothing to roll back')
        : parts.join(UiText.zh ? '，' : ', ');

    final failed = report.failures.isNotEmpty;
    showTopSnackBar(context,
      SnackBar(
        content: Text(failed ? '$summary · ${report.failures.first}' : summary),
        backgroundColor: failed ? tc.error : (report.reverted > 0 ? tc.ok : tc.warn),
        duration: Duration(seconds: failed ? 6 : 3),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  /// 按 Unicode 标量截断命令摘要：`String.substring` 按 UTF-16 code unit 切，
  /// 落点恰好在代理对中间时会把 emoji 劈成乱码（U+FFFD）。
  static String _clipCommand(String command, int maxRunes) {
    final runes = command.runes;
    if (runes.length <= maxRunes) return command;
    return '${String.fromCharCodes(runes.take(maxRunes))}…';
  }

  void _confirmTaskRollback(List<ChangeRecord> inExecutionOrder, String taskId) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: tc.cardElevated,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(
          UiText.t('回滚这次任务的全部变更？', 'Roll back every change of this task?'),
          style: TextStyle(color: tc.textMain, fontSize: fBody, fontWeight: FontWeight.w600),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              UiText.t(
                '将按逆序逐条撤销（先撤最后一步）。你在这之后手工改过的文件会被跳过，'
                    '不可逆的步骤会跳过并单独列出 —— 不会假装全部回滚成功。',
                'Changes are undone in reverse order (last step first). Files you edited '
                    'afterwards are skipped, irreversible steps are skipped and listed — '
                    'we never pretend everything was rolled back.',
              ),
              style: TextStyle(color: tc.textSub, fontSize: fSmall),
            ),
            const SizedBox(height: 8),
            for (final r in inExecutionOrder.reversed.take(5))
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  '· ${_clipCommand(r.command, 70)}',
                  style: TextStyle(
                    fontFamily: kMonoFontFamily,
                    fontFamilyFallback: kMonoFontFallback,
                    fontFeatures: kTabularFigures,
                    fontSize: fMicro,
                    color: r.isRollbackable ? tc.textMuted : tc.warn,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (inExecutionOrder.length > 5)
              Text(
                UiText.form('…等共 {length} 步', '…{length} steps in total', {'length': inExecutionOrder.length}),
                style: TextStyle(color: tc.textMuted, fontSize: fMicro),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.commonCancel, style: TextStyle(color: tc.textSub)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: tc.warn,
              foregroundColor: tc.onAccent,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _executeTaskRollback(inExecutionOrder, taskId);
            },
            child: Text(UiText.t('逆序回滚', 'Roll back')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final hosts = ref.watch(hostsProvider).valueOrNull ?? const <HostConfig>[];
    final hostById = <String, HostConfig>{
      for (final h in hosts) h.id: h,
    };
    return Scaffold(
      appBar: AppBar(
        title: _searching
            ? _buildSearchField(tc)
            : Text(
                _filter.hostId == null
                    ? l10n.changeRecordAllTitle
                    : _hostTitle(_filter.hostId!, hostById),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                // v4 §5 分节标题 19/700/(-0.03em)
                style: const TextStyle(
                  fontSize: _kSectionTitleSize,
                  fontWeight: FontWeight.w700,
                  letterSpacing: _kSectionTitleSize * _kSectionTitleTracking,
                  fontFamily: kFontFamily,
                  fontFamilyFallback: kFontFallback,
                ),
              ),
        actions: [
          if (_searching)
            IconButton(
              tooltip: UiText.t('退出搜索', 'Exit search'),
              icon: const Icon(Icons.close, size: 20),
              onPressed: _exitSearch,
            )
          else
            IconButton(
              tooltip: UiText.t('搜索', 'Search'),
              icon: const Icon(Icons.search, size: 20),
              onPressed: _enterSearch,
            ),
          _buildFilterMenu(l10n),
        ],
      ),
      body: GridBackground(
        major: true,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              children: [
                // 保留期导出提示条：两视图通用，用户关闭后本会话不再提示
                if (_showExportNotice) _buildExportNoticeBar(tc),
                // 筛选状态行：条件激活时明确展示，可逐项移除或一键清除（design §6.4）
                if (_filter.hasAnyCondition) _buildFilterBar(),
                Expanded(child: _buildBody(tc, l10n, hostById)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// AppBar 主机标题：优先主机显示名，找不到/为空回落 hostId
  String _hostTitle(String hostId, Map<String, HostConfig> hostById) {
    final name = hostById[hostId]?.name.trim() ?? '';
    return name.isEmpty ? hostId : name;
  }

  /// 列表主体：错误态 > 空/加载态 > 总览 / 明细
  Widget _buildBody(
      ThemeColors tc, AppLocalizations l10n, Map<String, HostConfig> hostById) {
    if (_loadFailed) return _buildErrorState(tc);
    if (_isHostOverview) {
      if (_hostSummaries.isEmpty) {
        return _loading
            ? Center(child: CircularProgressIndicator(color: tc.run))
            : _buildEmptyState(l10n);
      }
      return _buildOverviewList(tc, hostById);
    }
    if (_records.isEmpty) {
      return _loading
          ? Center(child: CircularProgressIndicator(color: tc.run))
          : _buildEmptyState(l10n);
    }
    return _buildDetailList(tc);
  }

  /// 保留期导出提示条：告知超期旧台账已先导出再裁剪，可关闭
  Widget _buildExportNoticeBar(ThemeColors tc) {
    final path = ChangeRecordsDao.lastExportPath ?? '';
    final days = ChangeRecordsDao.retention.inDays;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: pStandard, vertical: 6),
      decoration: BoxDecoration(
        color: tc.runBg,
        border: Border(bottom: BorderSide(color: tc.hairline)),
      ),
      child: Row(
        children: [
          Icon(Icons.inventory_2_outlined, size: 14, color: tc.run),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              UiText.form('超出保留期（{days} 天）的旧台账已导出到 {path}', 'Records older than {days} days were exported to {path}', {'days': days, 'path': path}),
              style: TextStyle(fontSize: fMicro, color: tc.textSub),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: UiText.t('知道了', 'Dismiss'),
            onPressed: () {
              ChangeRecordsDao.exportNoticePending = false;
              if (mounted) setState(() {});
            },
            icon: Icon(Icons.close, size: 14, color: tc.textSub),
            style: IconButton.styleFrom(
              minimumSize: const Size(24, 24),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }

  /// 错误态：查询失败且当前视图无数据时显示，可原地重试（保留当前分页）
  Widget _buildErrorState(ThemeColors tc) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.error_outline, size: 48, color: tc.error),
          const SizedBox(height: 8),
          Text(
            UiText.t('台账加载失败', 'Failed to load change records'),
            style: TextStyle(
                fontSize: fBody, color: tc.textSub, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Text(
            UiText.t('请检查本地数据库后重试',
                'Check the local database and try again'),
            style: TextStyle(fontSize: fMicro, color: tc.textMuted),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () => _loadRecords(resetPage: false),
            icon: const Icon(Icons.refresh, size: 16),
            label: Text(UiText.t('重试', 'Retry'),
                style: const TextStyle(fontSize: fSmall)),
            style: OutlinedButton.styleFrom(
              foregroundColor: tc.run,
              side: BorderSide(color: tc.borderHover),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 0),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }

  /// 全主机总览：汇总行 + 按主机聚合的卡片列表（懒加载）
  Widget _buildOverviewList(ThemeColors tc, Map<String, HostConfig> hostById) {
    final sumTotal = _hostSummaries.fold<int>(0, (sum, s) => sum + s.total);
    return ListView.builder(
      padding: const EdgeInsets.all(pStandard),
      itemCount: _hostSummaries.length + 1,
      itemBuilder: (ctx, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Text(
                  UiText.form('{length} 台主机', '{length} host(s)', {'length': _hostSummaries.length}),
                  style: TextStyle(
                      fontSize: fSmall,
                      fontWeight: FontWeight.w600,
                      color: tc.textBody),
                ),
                Text(
                  ' · ',
                  style: TextStyle(fontSize: fSmall, color: tc.textMuted),
                ),
                Flexible(
                  child: Text(
                    UiText.form('共 {v1} 条记录', '{v1} records in total', {'v1': _formatCount(sumTotal)}),
                    style: TextStyle(fontSize: fSmall, color: tc.textMuted),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          );
        }
        final summary = _hostSummaries[index - 1];
        return _buildHostCard(summary, hostById[summary.hostId]);
      },
    );
  }

  /// 主机聚合卡片：点击进入该主机明细（保留类型 / 回滚 / 关键字筛选）
  Widget _buildHostCard(HostChangeSummary s, HostConfig? host) {
    final tc = ThemeColors.of(context);
    final rawName = host?.name.trim() ?? '';
    final displayName = rawName.isNotEmpty ? rawName : s.hostId;
    final showHostId = displayName != s.hostId;
    final subLine = host == null
        ? s.hostId
        : (host.host.trim().isEmpty
            ? host.id
            : '${host.username.trim().isEmpty ? '' : '${host.username.trim()}@'}${host.host.trim()}');
    final hasFailed = s.rollbackFailed > 0;
    final accent = hasFailed ? tc.error : tc.run;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: tc.card,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rCard),
          side: BorderSide(color: tc.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(rCard),
          onTap: () => _applyFilter(_filter.withHost(s.hostId)),
          child: Padding(
            padding: const EdgeInsets.all(pCompact),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: hasFailed ? tc.errorBg : tc.runBg,
                    borderRadius: BorderRadius.circular(rXSmall),
                  ),
                  child: Icon(Icons.dns_outlined, size: 20, color: accent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: fBody,
                                fontWeight: FontWeight.w600,
                                color: tc.textMain,
                              ),
                            ),
                          ),
                          if (showHostId) ...[
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                s.hostId,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: kMonoFontFamily,
                                  fontFamilyFallback: kMonoFontFallback,
                                  fontFeatures: kTabularFigures,
                                  fontSize: fMicro,
                                  color: tc.textMuted,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: kMonoFontFamily,
                          fontFamilyFallback: kMonoFontFallback,
                          fontFeatures: kTabularFigures,
                          fontSize: fMicro,
                          color: tc.textMuted,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            UiText.form('最近变更 {v1}', 'Last change {v1}', {'v1': _formatShortTime(s.lastTimestamp)}),
                            style: TextStyle(
                              fontFamily: kMonoFontFamily,
                              fontFamilyFallback: kMonoFontFallback,
                              fontFeatures: kTabularFigures,
                              fontSize: fMicro,
                              color: tc.textMuted,
                            ),
                          ),
                          if (hasFailed)
                            _buildHostStatBadge(
                              state: InstrumentState.blocked,
                              icon: Icons.error_outline,
                              label: UiText.form('回滚失败 {rollbackFailed}', 'Rollback failed {rollbackFailed}', {'rollbackFailed': s.rollbackFailed}),
                            ),
                          if (s.rollbackable > 0)
                            _buildHostStatBadge(
                              state: InstrumentState.rolledBack,
                              icon: Icons.undo,
                              label: UiText.form('可撤销 {rollbackable}', 'Rollbackable {rollbackable}', {'rollbackable': s.rollbackable}),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _formatCount(s.total),
                          style: _monoStyle(tc.textMain, size: fTitle)
                              .copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(width: 2),
                        Icon(Icons.chevron_right,
                            size: 16, color: tc.textMuted),
                      ],
                    ),
                    Text(
                      UiText.t('条记录', 'records'),
                      style: TextStyle(fontSize: fMicro, color: tc.textMuted),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 主机卡片上的状态徽标（回滚失败 / 可撤销）
  Widget _buildHostStatBadge({
    required InstrumentState state,
    required IconData icon,
    required String label,
  }) {
    return StatusBadge(
      state: state,
      label: label,
      dense: true,
      icon: icon,
    );
  }

  /// 单主机时间线明细：头部行 + 任务头/记录卡 + 分页页脚（懒加载）
  Widget _buildDetailList(ThemeColors tc) {
    final rows = _buildLedgerRows(_records);
    final hasMore = _records.length < _total;
    return ListView.builder(
      padding: const EdgeInsets.all(pStandard),
      itemCount: 1 + rows.length + (hasMore ? 1 : 0),
      itemBuilder: (ctx, index) {
        if (index == 0) return _buildDetailHeader(tc);
        final rowIndex = index - 1;
        if (rowIndex >= rows.length) return _buildLoadMoreFooter(tc);
        final row = rows[rowIndex];
        return switch (row) {
          _TaskHeaderRow(:final taskId) => _buildTaskHeader(taskId),
          _RecordRow(:final record) => _buildRecordCard(record),
        };
      },
    );
  }

  /// 明细头部：从总览进来时可返回「全部主机」，右侧显示筛选命中总数
  Widget _buildDetailHeader(ThemeColors tc) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          if (widget.hostId == null)
            Tooltip(
              message: UiText.t('返回主机列表', 'Back to all hosts'),
              child: InkWell(
                onTap: () => _applyFilter(_filter.withHost(null)),
                borderRadius: BorderRadius.circular(rXSmall),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.arrow_back, size: 14, color: tc.run),
                      const SizedBox(width: 4),
                      Text(
                        UiText.t('全部主机', 'All hosts'),
                        style: TextStyle(
                            fontSize: fSmall,
                            fontWeight: FontWeight.w500,
                            color: tc.run),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          const Spacer(),
          Text(
            UiText.form('共 {v1} 条', '{v1} total', {'v1': _formatCount(_total)}),
            style: TextStyle(fontSize: fMicro, color: tc.textMuted),
          ),
        ],
      ),
    );
  }

  /// 千分位计数（如 1,284）：主机卡片/汇总行到千条量级时一眼可读
  String _formatCount(int n) => n
      .toString()
      .replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');

  /// AppBar 内嵌搜索框（WP5 / design §6.4）：实时按关键字过滤，清空即退出。
  /// v4 §5：搜索框高 34、rButton 方角、canvas 底、聚焦 run 边框+外环。
  Widget _buildSearchField(ThemeColors tc) {
    return InstrumentField(
      height: _kSearchFieldHeight,
      focusNode: _searchFocus,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: TextField(
        controller: _searchController,
        focusNode: _searchFocus,
        autofocus: true,
        style: TextStyle(fontSize: fBody, color: tc.textMain),
        cursorColor: tc.run,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          isDense: true,
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          hintText: UiText.t(
              '搜索命令、对象、主机、类型', 'Search command, target, host, type'),
          hintStyle: TextStyle(fontSize: fBody, color: tc.textMuted),
          suffixIcon: _searchController.text.isEmpty
              ? null
              : IconButton(
                  tooltip: UiText.t('清除搜索', 'Clear search'),
                  icon: Icon(Icons.close, size: 16, color: tc.textSub),
                  onPressed: _exitSearch,
                ),
          suffixIconConstraints:
              const BoxConstraints(minWidth: 28, minHeight: 28),
        ),
        onChanged: _onSearchChanged,
      ),
    );
  }

  /// 筛选菜单（WP5 / design §6.4）：全部记录 / 仅可撤销 / 仅回滚失败 /
  /// 仅当前主机（从主机页进入时）/ 按类型（二级选择框），每项带选中态标记
  Widget _buildFilterMenu(AppLocalizations l10n) {
    final allSelected = _filter.hostId == null &&
        _filter.type == null &&
        !_filter.onlyRollbackable &&
        !_filter.onlyRollbackFailed;
    final typeLabel = _filter.type == null
        ? UiText.t('按类型', 'By type')
        : '${UiText.t('按类型', 'By type')}${UiText.zh ? '：' : ': '}${_typeLabel(_filter.type!)}';
    return PopupMenuButton<_FilterMenuAction>(
      tooltip: UiText.t('筛选', 'Filter'),
      icon: const Icon(Icons.filter_list, size: 20),
      onSelected: _onFilterMenu,
      itemBuilder: (ctx) => [
        _buildFilterMenuItem(
            _FilterMenuAction.all, l10n.changeRecordFilterAll, allSelected),
        _buildFilterMenuItem(_FilterMenuAction.rollbackable,
            l10n.changeRecordFilterRollbackable, _filter.onlyRollbackable),
        _buildFilterMenuItem(
            _FilterMenuAction.rollbackFailed,
            UiText.t('仅回滚失败', 'Rollback failed only'),
            _filter.onlyRollbackFailed),
        if (widget.hostId != null)
          _buildFilterMenuItem(_FilterMenuAction.thisHost,
              l10n.changeRecordFilterThisHost, _filter.hostId == widget.hostId),
        _buildFilterMenuItem(
            _FilterMenuAction.byType, typeLabel, _filter.type != null),
      ],
    );
  }

  PopupMenuItem<_FilterMenuAction> _buildFilterMenuItem(
      _FilterMenuAction action, String label, bool selected) {
    final tc = ThemeColors.of(context);
    return PopupMenuItem<_FilterMenuAction>(
      value: action,
      height: 36,
      child: Row(
        children: [
          SizedBox(
            width: 18,
            child:
                selected ? Icon(Icons.check, size: 16, color: tc.run) : null,
          ),
          const SizedBox(width: 6),
          Text(label,
              style: TextStyle(
                fontSize: fSmall,
                color: selected ? tc.run : tc.textMain,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              )),
        ],
      ),
    );
  }

  void _onFilterMenu(_FilterMenuAction action) {
    switch (action) {
      case _FilterMenuAction.all:
        // 全部记录：清掉主机 / 类型 / 回滚状态筛选；搜索关键字由搜索框独立管理
        _applyFilter(_filter
            .withHost(null)
            .withType(null)
            .withRollbackMode(onlyRollbackable: false, onlyRollbackFailed: false));
        break;
      case _FilterMenuAction.rollbackable:
        _applyFilter(_filter
            .withType(null)
            .withRollbackMode(onlyRollbackable: true, onlyRollbackFailed: false));
        break;
      case _FilterMenuAction.rollbackFailed:
        _applyFilter(_filter
            .withType(null)
            .withRollbackMode(onlyRollbackable: false, onlyRollbackFailed: true));
        break;
      case _FilterMenuAction.thisHost:
        _applyFilter(_filter.withHost(widget.hostId));
        break;
      case _FilterMenuAction.byType:
        _pickTypeFilter();
        break;
    }
  }

  /// 按类型筛选的二级选择框（design §6.4）：覆盖全部 [ChangeType]（含安装 / 服务 / 文件 / 权限 / 其他）
  Future<void> _pickTypeFilter() async {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final choice = await showDialog<_TypeChoice>(
      context: context,
      builder: (ctx) => SimpleDialog(
        backgroundColor: tc.cardElevated,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        titlePadding: const EdgeInsets.fromLTRB(pLarge, pLarge, pLarge, 8),
        title: Text(UiText.t('按类型筛选', 'Filter by type'),
            style: TextStyle(
                color: tc.textMain, fontSize: fBody, fontWeight: FontWeight.w600)),
        children: [
          _buildTypeOption(ctx, tc, const _TypeChoice(null),
              UiText.t('全部类型', 'All types')),
          for (final type in ChangeType.values)
            _buildTypeOption(ctx, tc, _TypeChoice(type), _typeLabel(type)),
          Padding(
            padding: const EdgeInsets.only(right: 8, bottom: 8),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l10n.commonCancel,
                    style: TextStyle(color: tc.textSub)),
              ),
            ),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    _applyFilter(_filter.withType(choice.type));
  }

  Widget _buildTypeOption(
      BuildContext ctx, ThemeColors tc, _TypeChoice choice, String label) {
    final selected = _filter.type == choice.type;
    return SimpleDialogOption(
      onPressed: () => Navigator.pop(ctx, choice),
      padding: const EdgeInsets.symmetric(horizontal: pLarge, vertical: 10),
      child: Row(
        children: [
          SizedBox(
            width: 20,
            child:
                selected ? Icon(Icons.check, size: 16, color: tc.run) : null,
          ),
          const SizedBox(width: 8),
          Text(label,
              style: TextStyle(
                fontSize: fBody,
                color: selected ? tc.run : tc.textMain,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              )),
        ],
      ),
    );
  }

  /// 筛选状态行：把当前生效的条件逐个列成可移除的 Chip，避免用户忘记还开着筛选
  Widget _buildFilterBar() {
    final tc = ThemeColors.of(context);
    final sep = UiText.zh ? '：' : ': ';
    final chips = <Widget>[];
    final hostId = _filter.hostId;
    if (hostId != null) {
      final hostName =
          ref.read(hostsProvider.notifier).getHostById(hostId)?.name ?? hostId;
      chips.add(_buildFilterChip(UiText.form('主机{sep}{hostName}', 'Host{sep}{hostName}', {'sep': sep, 'hostName': hostName}),
          () => _applyFilter(_filter.withHost(null))));
    }
    if (_filter.type != null) {
      chips.add(_buildFilterChip(
          '${UiText.t('类型', 'Type')}$sep${_typeLabel(_filter.type!)}',
          () => _applyFilter(_filter.withType(null))));
    }
    if (_filter.onlyRollbackable) {
      chips.add(_buildFilterChip(UiText.t('仅可撤销', 'Rollbackable only'),
          () => _applyFilter(_filter.withRollbackMode(
              onlyRollbackable: false,
              onlyRollbackFailed: _filter.onlyRollbackFailed))));
    }
    if (_filter.onlyRollbackFailed) {
      chips.add(_buildFilterChip(UiText.t('仅回滚失败', 'Rollback failed only'),
          () => _applyFilter(_filter.withRollbackMode(
              onlyRollbackable: _filter.onlyRollbackable,
              onlyRollbackFailed: false))));
    }
    final kw = _filter.keyword.trim();
    if (kw.isNotEmpty) {
      chips.add(_buildFilterChip('${UiText.t('搜索', 'Search')}$sep$kw',
          () => _applyFilter(_filter.withoutKeyword())));
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: pStandard, vertical: 6),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tc.border)),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          ...chips,
          if (_filter != _defaultFilter)
            TextButton(
              onPressed: () => _applyFilter(_defaultFilter),
              style: TextButton.styleFrom(
                foregroundColor: tc.textSub,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
                minimumSize: const Size(0, 24),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(UiText.t('清除筛选', 'Clear filters'),
                  style: const TextStyle(fontSize: fMicro)),
            ),
        ],
      ),
    );
  }

  Widget _buildFilterChip(String label, VoidCallback onDeleted) {
    final tc = ThemeColors.of(context);
    return Container(
      padding: const EdgeInsets.only(left: 8, right: 2),
      decoration: BoxDecoration(
        color: tc.runBg,
        borderRadius: BorderRadius.circular(rXSmall),
        border: Border.all(color: tc.runLine),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: fMicro,
                    color: tc.run,
                    fontWeight: FontWeight.w500)),
          ),
          InkWell(
            onTap: onDeleted,
            borderRadius: BorderRadius.circular(rXSmall),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(Icons.close, size: 12, color: tc.run),
            ),
          ),
        ],
      ),
    );
  }

  /// 空列表：区分「暂无改动记录」与「筛选/搜索后没有命中」（WP5）
  Widget _buildEmptyState(AppLocalizations l10n) {
    final tc = ThemeColors.of(context);
    final filtered = _filter != _defaultFilter;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.history, size: 48, color: tc.textMuted),
          const SizedBox(height: 8),
          Text(
            filtered
                ? UiText.t('没有符合条件的记录', 'No matching records')
                : l10n.changeRecordEmpty,
            style: TextStyle(color: tc.textSub, fontSize: fBody),
          ),
          const SizedBox(height: 4),
          Text(
            filtered
                ? UiText.t('试试清除筛选或换一个关键词',
                    'Try clearing filters or a different keyword')
                : l10n.changeRecordEmptyHint,
            style: TextStyle(color: tc.textMuted, fontSize: fSmall),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  /// 分页脚（WP5 / design §6.4）：还有未取回的记录时出现。
  /// 计数以 SQL 总数 [_total] 为准（不再拿内存里已取到的条数当总数）；
  /// 翻页查询在飞时按钮换成小菊花，避免重复点击叠加请求。
  Widget _buildLoadMoreFooter(ThemeColors tc) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      child: Column(
        children: [
          Text(
            UiText.form('已显示 {length} / 共 {v2}', 'Showing {length} of {v2}', {'length': _records.length, 'v2': _formatCount(_total)}),
            style: TextStyle(fontSize: fMicro, color: tc.textMuted),
          ),
          const SizedBox(height: 6),
          if (_loading)
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2, color: tc.run),
            )
          else
            OutlinedButton.icon(
              onPressed: _loadMore,
              icon: const Icon(Icons.expand_more, size: 16),
              label: Text(UiText.t('加载更多', 'Load more'),
                  style: const TextStyle(fontSize: fSmall)),
              style: OutlinedButton.styleFrom(
                foregroundColor: tc.run,
                side: BorderSide(color: tc.borderHover),
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 0),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
        ],
      ),
    );
  }

  /// 翻页：可见条数加一页后按原筛选重查（不清空已有结果，页脚显示进度）
  void _loadMore() {
    if (_loading) return;
    _visibleCount += _pageSize;
    _loadRecords(resetPage: false);
  }

  /// WP2: 同一 Agent 任务产生的变更聚成一组，任务之间用分隔头标记。
  /// 没有 taskId 的历史记录保持原样（旧数据不能因为新分组逻辑消失）。
  /// 产出行模型而非 Widget 列表：明细用 ListView.builder 懒加载时才逐行建树。
  List<_LedgerRow> _buildLedgerRows(List<ChangeRecord> records) {
    final rows = <_LedgerRow>[];
    String? currentTask;
    for (final record in records) {
      if (record.taskId != null && record.taskId != currentTask) {
        currentTask = record.taskId;
        rows.add(_TaskHeaderRow(record.taskId!));
      } else if (record.taskId == null) {
        currentTask = null;
      }
      rows.add(_RecordRow(record));
    }
    return rows;
  }

  Widget _buildTaskHeader(String taskId) {
    final tc = ThemeColors.of(context);
    final shortId = taskId.length <= 8 ? taskId : taskId.substring(0, 8);
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 6, left: 2),
      child: Row(
        children: [
          Icon(Icons.auto_awesome, size: 11, color: tc.run),
          const SizedBox(width: 4),
          Text(
            '${UiText.t('任务', 'Task')} · $shortId',
            style: TextStyle(
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              fontFeatures: kTabularFigures,
              fontSize: fMicro,
              color: tc.run,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(child: Divider(color: tc.border, height: 1)),
        ],
      ),
    );
  }

  /// 按时间倒序的记录算每个会话最新的那条 id（首见即最新）。
  static Map<String, String> _computeTaskHeads(List<ChangeRecord> records) {
    final heads = <String, String>{};
    for (final r in records) {
      final conv = r.conversationId;
      if (conv == null || conv.isEmpty) continue;
      heads.putIfAbsent(conv, () => r.id);
    }
    return heads;
  }

  /// 把台账按"一次任务"分组：同一 conversationId 的多条变更属于同一次任务。
  ///
  /// 两件事分两个来源，别混：
  /// - **步骤**：该任务的全量变更（执行顺序）。必须来自未筛选的批量查询
  ///   （[_taskStepsByConv]，由 [ChangeRecordService.getTaskStepsBatch] 按会话
  ///   另取）—— 页面可能正开着"只看可回滚"或"只看某主机"，用过滤后的列表
  ///   会让步数偏小，更糟的是"回滚本任务"只回滚了被筛出来的那几台。
  /// - **入口位置**：只在**当前筛选结果里**该任务最新那条上挂按钮，否则同一任务
  ///   会冒出 N 个入口；也不能按全量最新那条判定，否则筛选把最新那条藏起来后
  ///   按钮就彻底消失了。最新条 id 用 build 预计算的 [_taskHeadsByConv]，
  ///   避免每张卡片扫一遍 `_records` 的 O(n²) 开销。
  ({List<ChangeRecord> steps, bool isTaskHead}) _taskGroupOf(ChangeRecord record) {
    final convId = record.conversationId;
    if (convId == null || convId.isEmpty) {
      return (steps: [record], isTaskHead: false);
    }
    final steps = _taskStepsByConv[convId] ?? const <ChangeRecord>[];
    return (
      steps: steps.isEmpty ? [record] : steps,
      isTaskHead: _taskHeadsByConv[convId] == record.id,
    );
  }

  /// 回滚状态徽标（WP2 / design §6.1）：占卡片头部原「已撤销」位置，
  /// 按 effectiveRollbackStatus 渲染；none 不显示。
  /// v4：成功=已回滚(warn 回看提示)、失败=blocked、跳过=waiting、未处理=untested。
  Widget _buildRollbackStatusBadge(ChangeRollbackStatus status) {
    final l10n = AppLocalizations.of(context)!;
    final (InstrumentState state, String label) = switch (status) {
      ChangeRollbackStatus.success =>
        (InstrumentState.rolledBack, l10n.changeRecordRolledBack),
      ChangeRollbackStatus.failed =>
        (InstrumentState.blocked, UiText.t('回滚失败', 'Rollback failed')),
      ChangeRollbackStatus.skippedUserModified =>
        (InstrumentState.waiting, UiText.t('已跳过·被手工修改', 'Skipped · edited by you')),
      ChangeRollbackStatus.skippedIrreversible =>
        (InstrumentState.waiting, UiText.t('已跳过·不可逆', 'Skipped · irreversible')),
      ChangeRollbackStatus.notProcessed =>
        (InstrumentState.untested, UiText.t('未处理', 'Not processed')),
      ChangeRollbackStatus.none => (InstrumentState.untested, ''),
    };
    if (status == ChangeRollbackStatus.none) return const SizedBox.shrink();
    return StatusBadge(state: state, label: label, dense: true);
  }

  void _toggleExpanded(String recordId) {
    setState(() {
      if (!_expandedIds.add(recordId)) {
        _expandedIds.remove(recordId);
      }
    });
  }

  /// 展开/收起详情入口（WP1 / design §6.2），位于命令框与底栏之间。
  /// 命中区按整行高度放大到 32（真机核对：12px 字号 + 16px 图标 + 2px 内边距
  /// 仅约 20px 高，鼠标容易点空），视觉仍是弱化的小字。
  Widget _buildDetailsToggle(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final expanded = _expandedIds.contains(record.id);
    return InkWell(
      onTap: () => _toggleExpanded(record.id),
      borderRadius: BorderRadius.circular(rXSmall),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(expanded ? Icons.expand_less : Icons.expand_more,
                  size: 16, color: tc.textSub),
              const SizedBox(width: 2),
              Text(
                expanded
                    ? UiText.t('收起详情', 'Hide details')
                    : UiText.t('展开详情', 'Show details'),
                style: TextStyle(
                    fontSize: fMicro,
                    color: tc.textSub,
                    fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 详情四段：这条命令做什么 / 影响范围 / 回滚方式 / 执行证据
  /// （WP1 + WP3 + WP4 / design §6.2）。内容全部来自 [RiskExplainer]，页面只拼装。
  Widget _buildDetailsPanel(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final explanation = _explain(record);
    final verdict = explanation.reversibility;
    final isLegacy = record.isLegacyFileToolRecord;
    final isToolSource = ChangeRecordSource.isToolSource(record.source);
    final sections = <Widget>[];

    // ── 1. 这条命令做什么 ─────────────────────────────────────────────
    // 推断不是事实：other 类型与 unknown 可逆性都明确写"请以实际结果为准"。
    // 旧文件工具记录（command 是展示串）只显示影响说明，不显示推断标注/原因。
    final unknownLevel =
        verdict != null && verdict.applicable && verdict.level == Reversibility.unknown;
    final needsCaveat =
        !isLegacy && (record.type == ChangeType.other || unknownLevel);
    final impact = needsCaveat
        ? '${explanation.impact}${UiText.t('（按命令推断，请以实际结果为准）', ' (inferred from the command; rely on the actual result)')}'
        : explanation.impact;
    final whatChildren = <Widget>[
      Text(impact,
          style: TextStyle(fontSize: fSmall, color: tc.textBody, height: 1.4)),
    ];
    if (!isLegacy) {
      final meta = <String>[
        isToolSource
            ? UiText.t('按工具声明', 'Declared by tool')
            : UiText.t('按命令推断', 'Inferred from command'),
      ];
      final reason = explanation.reason?.trim();
      if (reason != null && reason.isNotEmpty) {
        meta.add(UiText.form('原因：{reason}', 'Reason: {reason}', {'reason': reason}));
      }
      whatChildren.add(Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Text(meta.join(' · '),
            style: TextStyle(
                fontSize: fMicro, color: tc.textMuted, height: 1.35)),
      ));
    }
    sections.add(_detailSection(UiText.t('这条命令做什么', 'What this command does'), whatChildren));

    // ── 2. 影响范围 ───────────────────────────────────────────────────
    final scopeChildren = <Widget>[];
    final host = ref.read(hostsProvider.notifier).getHostById(record.hostId);
    final hostName = host?.name ?? record.hostId;
    scopeChildren.add(_detailLine(UiText.t('主机', 'Host'), hostName,
        valueStyle: TextStyle(fontSize: fSmall, color: tc.textBody, height: 1.4)));
    final targets = record.targets;
    if (targets != null && targets.isNotEmpty) {
      scopeChildren.add(_detailLine(
          UiText.t('对象', 'Target'), targets.join('、'),
          valueStyle: _monoStyle(tc.textBody)));
    }
    // 可逆性等级只对"非旧记录 + 有判定且适用"展示
    if (!isLegacy && verdict != null && verdict.applicable) {
      final level = verdict.level;
      final revLabel = switch (level) {
        Reversibility.full => UiText.t('可完整还原', 'Fully restorable'),
        Reversibility.partial => UiText.t('部分还原', 'Partially restorable'),
        Reversibility.none => UiText.t('不可还原', 'Not restorable'),
        Reversibility.unknown => UiText.t('无法判定', 'Undetermined'),
      };
      final revColor = switch (level) {
        Reversibility.full => tc.ok,
        Reversibility.partial => tc.warn,
        Reversibility.none => tc.error,
        Reversibility.unknown => tc.textSub,
      };
      scopeChildren.add(_detailLine(UiText.t('可逆性', 'Reversibility'), revLabel,
          valueStyle: TextStyle(
              fontSize: fSmall,
              color: revColor,
              fontWeight: FontWeight.w600,
              height: 1.4)));
      final note = verdict.note.trim();
      if (note.isNotEmpty) {
        scopeChildren.add(Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Text(note,
              style: TextStyle(fontSize: fMicro, color: tc.textSub, height: 1.35)),
        ));
      }
      final manualHint = verdict.manualHint?.trim();
      if (manualHint != null && manualHint.isNotEmpty) {
        scopeChildren.add(SelectableText(
          UiText.form('建议先手工快照：{manualHint}', 'Snapshot manually first: {manualHint}', {'manualHint': manualHint}),
          style: _monoStyle(tc.textMuted, size: fMicro),
        ));
      }
    }
    sections.add(_detailSection(UiText.t('影响范围', 'Scope of impact'), scopeChildren));

    // ── 3. 回滚方式 ───────────────────────────────────────────────────
    final rollbackChildren = _buildRollbackChildren(record, explanation);
    if (rollbackChildren.isNotEmpty) {
      sections.add(_detailSection(UiText.t('回滚方式', 'How to roll back'), rollbackChildren));
    }

    // ── 4. 执行证据（WP3 + WP4；旧记录 / 无证据整段隐藏）─────────────────
    final evidenceChildren = _buildEvidenceChildren(record);
    if (evidenceChildren.isNotEmpty) {
      sections.add(_detailSection(UiText.t('执行证据', 'Execution evidence'), evidenceChildren));
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: tc.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < sections.length; i++) ...[
            if (i > 0)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Divider(height: 1, thickness: 1, color: tc.hairline),
              ),
            sections[i],
          ],
        ],
      ),
    );
  }

  Widget _detailSection(String title, List<Widget> children) {
    final tc = ThemeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: TextStyle(
                fontSize: fMicro, color: tc.textSub, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        ...children,
      ],
    );
  }

  /// 「标签：值」行：值可换行并支持单独着色 / 等宽（Text.rich 自动折行，不溢出）
  Widget _detailLine(String label, String value, {TextStyle? valueStyle}) {
    final tc = ThemeColors.of(context);
    final sep = UiText.zh ? '：' : ': ';
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Text.rich(
        TextSpan(
          style: TextStyle(fontSize: fSmall, color: tc.textSub, height: 1.4),
          children: [
            TextSpan(text: '$label$sep'),
            TextSpan(text: value, style: valueStyle),
          ],
        ),
      ),
    );
  }

  /// 「结论 — 依据」形式的一行（如「不可自动撤销 — <note>」），结论着色、依据用弱文本
  Widget _rollbackStatement(String headline, String detail, Color color) {
    final tc = ThemeColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Text.rich(
        TextSpan(
          style: TextStyle(fontSize: fSmall, color: tc.textSub, height: 1.4),
          children: [
            TextSpan(
                text: '$headline — ',
                style: TextStyle(color: color, fontWeight: FontWeight.w600)),
            TextSpan(text: detail),
          ],
        ),
      ),
    );
  }

  /// 回滚方式段（WP1 / design §4.4 渲染口径 + §6.2）：
  /// 1) 已落库事实（本机还原对 / 回滚命令）优先；
  /// 2) 否则按可逆性判定（full / partial / none / unknown）渲染，旧记录不显示等级；
  /// 3) 否则回落到工具 restoreHint 或"无自动回滚方式"；
  /// 只读不适用（!applicable）且无落库事实时整段不渲染。
  /// 最后追加已落库的回滚结果记录行（如「已于 12/19 10:03 撤销成功」）。
  List<Widget> _buildRollbackChildren(
      ChangeRecord record, RiskExplanation explanation) {
    final tc = ThemeColors.of(context);
    final isLegacy = record.isLegacyFileToolRecord;
    final verdict = explanation.reversibility;
    final children = <Widget>[];

    // 优先级 1：记录上已落库的回滚事实
    var hasStoredMethod = false;
    if (record.isLocalFileRestore) {
      children.add(_detailLine(
        UiText.t('还原本机文件', 'Restore local file'),
        '${record.localRestoreFrom} → ${record.localRestoreTo}',
        valueStyle: _monoStyle(tc.textBody),
      ));
      hasStoredMethod = true;
    } else {
      final cmd = record.rollbackCommand?.trim();
      if (cmd != null && cmd.isNotEmpty) {
        children.add(_detailLine(
          UiText.t('可直接撤销', 'Rollback command'),
          cmd,
          valueStyle: _monoStyle(tc.terminalGreen),
        ));
        hasStoredMethod = true;
      }
    }

    final readOnlyNotApplicable =
        !isLegacy && verdict != null && !verdict.applicable;
    final hintRaw = explanation.restoreHint?.trim();
    final hint = (hintRaw == null || hintRaw.isEmpty)
        ? null
        : _stripRestorePrefix(hintRaw);

    // 旧记录（source == null 的文件类记录）command 是展示串：design §6.2 要求
    // 只显示「这条命令做什么」与已落库的回滚事实，不再给出推断性的回滚结论
    // （"无自动回滚方式"对展示串毫无意义，还可能与实际可还原的事实矛盾）。
    if (!hasStoredMethod && !readOnlyNotApplicable && !isLegacy) {
      if (verdict != null && verdict.applicable) {
        // 优先级 2：按可逆性判定渲染（判定来源：ReversibilityAssessor）
        final note = verdict.note.trim();
        switch (verdict.level) {
          case Reversibility.full:
            if (hint != null) {
              children.add(Text(hint,
                  style: TextStyle(fontSize: fSmall, color: tc.textBody, height: 1.4)));
            } else {
              children.add(_rollbackStatement(
                  UiText.t('可完整还原', 'Fully restorable'), note, tc.ok));
            }
            break;
          case Reversibility.partial:
          case Reversibility.none:
            children.add(_rollbackStatement(
              UiText.t('不可自动撤销', 'No automatic rollback'),
              note,
              verdict.level == Reversibility.partial ? tc.warn : tc.error,
            ));
            if (hint != null) {
              children.add(Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(hint,
                    style: TextStyle(
                        fontSize: fMicro, color: tc.textMuted, height: 1.35)),
              ));
            }
            break;
          case Reversibility.unknown:
            // 判不出来 ≠ 不可回滚：不能写"不可自动撤销"
            children.add(_rollbackStatement(
                UiText.t('无法确认是否能还原', 'Cannot confirm restorability'),
                note,
                tc.textSub));
            // 判不出时工具仍可能给出有事实依据的还原提示（如任务级快照），
            // 附在结论下方供参考，但不改变"不确定"的口径
            if (hint != null) {
              children.add(Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(hint,
                    style: TextStyle(
                        fontSize: fMicro, color: tc.textMuted, height: 1.35)),
              ));
            }
            break;
        }
      } else {
        // 优先级 3：无判定（工具未登记 / verdict == null）→ 还原提示或明说无自动回滚方式
        if (hint != null) {
          children.add(Text(hint,
              style: TextStyle(fontSize: fSmall, color: tc.textBody, height: 1.4)));
        } else {
          children.add(Text(
            UiText.t('无自动回滚方式', 'No automatic rollback available'),
            style: TextStyle(fontSize: fSmall, color: tc.textSub, height: 1.4),
          ));
        }
      }
    }

    // 已落库的回滚结果（成功 / 失败 / 跳过 / 未处理），none 不显示
    final outcomeLine = _buildRollbackOutcomeLine(record);
    if (outcomeLine != null) children.add(outcomeLine);
    return children;
  }

  /// 回滚记录行（WP2 / design §6.2 示例）：时间格式 MM/DD HH:mm
  Widget? _buildRollbackOutcomeLine(ChangeRecord record) {
    final status = record.effectiveRollbackStatus;
    if (status == ChangeRollbackStatus.none) return null;
    final tc = ThemeColors.of(context);
    final zh = UiText.zh;
    final at = record.rollbackAt;
    final time = at == null ? '' : _formatShortTime(at);
    final error = record.rollbackError?.trim();
    final String text;
    var color = tc.textSub;
    switch (status) {
      case ChangeRollbackStatus.none:
        return null;
      case ChangeRollbackStatus.success:
        text = zh
            ? '回滚记录：${time.isEmpty ? '' : '已于 $time '}撤销成功'
            : 'Rollback: undone successfully${time.isEmpty ? '' : ' at $time'}';
        break;
      case ChangeRollbackStatus.failed:
        final err = (error == null || error.isEmpty)
            ? (zh ? '原因未知' : 'unknown reason')
            : error;
        text = zh
            ? '回滚记录：${time.isEmpty ? '' : '$time '}失败：$err'
            : 'Rollback: failed${time.isEmpty ? '' : ' at $time'}: $err';
        color = tc.error;
        break;
      case ChangeRollbackStatus.skippedUserModified:
        text = zh
            ? '回滚记录：${time.isEmpty ? '' : '$time '}已跳过（被手工修改）'
            : 'Rollback: skipped (edited by you)${time.isEmpty ? '' : ' at $time'}';
        break;
      case ChangeRollbackStatus.skippedIrreversible:
        text = zh
            ? '回滚记录：${time.isEmpty ? '' : '$time '}已跳过（不可逆）'
            : 'Rollback: skipped (irreversible)${time.isEmpty ? '' : ' at $time'}';
        break;
      case ChangeRollbackStatus.notProcessed:
        text = zh
            ? '回滚记录：${time.isEmpty ? '' : '$time '}未处理'
            : 'Rollback: not processed${time.isEmpty ? '' : ' at $time'}';
        break;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(text,
          style: TextStyle(fontSize: fMicro, color: color, height: 1.4)),
    );
  }

  /// 执行证据段（WP3 + WP4 / design §6.2）：退出码 / 耗时 / 输出摘要 / diff 行级统计。
  /// 没有任何证据时返回空列表 → 整段隐藏（旧记录自然降级）。
  List<Widget> _buildEvidenceChildren(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final children = <Widget>[];

    final exitCode = record.exitCode;
    final durationMs = record.durationMs;
    final metrics = <String>[
      if (exitCode != null) UiText.form('退出码 {exitCode}', 'Exit code {exitCode}', {'exitCode': exitCode}),
      if (durationMs != null)
        UiText.form('耗时 {v1}', 'Duration {v1}', {'v1': _formatDurationMs(durationMs)}),
    ];
    if (metrics.isNotEmpty) {
      children.add(Text(metrics.join(' · '), style: _monoStyle(tc.textBody)));
    }

    final excerpt = record.outputExcerpt?.trim();
    if (excerpt != null && excerpt.isNotEmpty) {
      if (children.isNotEmpty) children.add(const SizedBox(height: 6));
      children.add(Text(UiText.t('输出摘要', 'Output excerpt'),
          style: TextStyle(
              fontSize: fMicro, color: tc.textMuted, fontWeight: FontWeight.w500)));
      children.add(const SizedBox(height: 4));
      // 已脱敏（写入时过 SecretRedactor 且截断到尾部 400 字符），此处不再二次脱敏。
      // SelectableText 无 overflow 参数：用 maxLines 限制展示高度，完整尾部摘要
      // 仍可被选中复制。
      children.add(Container(
        width: double.infinity,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: tc.bg,
          borderRadius: BorderRadius.circular(rXSmall),
          border: Border.all(color: tc.hairline),
        ),
        child: SelectableText(
          excerpt,
          maxLines: _outputExcerptMaxLines,
          style: _monoStyle(tc.textSub),
        ),
      ));
    }

    final additions = record.diffAdditions;
    final deletions = record.diffDeletions;
    if (additions != null || deletions != null) {
      if (children.isNotEmpty) children.add(const SizedBox(height: 4));
      children.add(Text.rich(
        TextSpan(
          style: _monoStyle(tc.textSub, size: fMicro),
          children: [
            TextSpan(
                text: '+${additions ?? 0}',
                style: TextStyle(color: tc.ok, fontWeight: FontWeight.w600)),
            const TextSpan(text: ' '),
            TextSpan(
                text: '-${deletions ?? 0}',
                style: TextStyle(color: tc.error, fontWeight: FontWeight.w600)),
          ],
        ),
      ));
    }
    return children;
  }

  Widget _buildRecordCard(ChangeRecord record) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final host = ref.read(hostsProvider.notifier).getHostById(record.hostId);
    final hostName = host?.name ?? record.hostId;
    final typeColor = _typeColor(record.type);
    final taskGroup = _taskGroupOf(record);
    final rollbackStatus = record.effectiveRollbackStatus;
    final expanded = _expandedIds.contains(record.id);
    final rollbackError = record.rollbackError?.trim();

    return Card(
      color: tc.card,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(rCard),
        side: BorderSide(color: tc.border),
      ),
      child: Padding(
        padding: const EdgeInsets.all(pCompact),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 头部：类型 + 状态徽标（WP2） + 时间 + 成功/失败
            Row(
              children: [
                Icon(_typeIcon(record.type), size: 14, color: typeColor),
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: typeColor.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(rXSmall),
                    border: Border.all(color: typeColor.withValues(alpha: 0.3)),
                  ),
                  child: Text(
                    _typeLabel(record.type),
                    style: TextStyle(
                      fontSize: fMicro,
                      color: typeColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                // 原「已撤销」位置扩展为 6 种回滚状态徽标（none 不显示）
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _buildRollbackStatusBadge(rollbackStatus),
                  ),
                ),
                const SizedBox(width: 6),
                Text(_formatTime(record.timestamp),
                    style: TextStyle(
                        fontSize: fMicro,
                        color: tc.textSub,
                        fontFamily: kMonoFontFamily,
                        fontFamilyFallback: kMonoFontFallback,
                        fontFeatures: kTabularFigures)),
                const SizedBox(width: 6),
                StatusBadge(
                  state: record.success
                      ? InstrumentState.done
                      : InstrumentState.blocked,
                  label: record.success
                      ? l10n.changeRecordSuccess
                      : l10n.changeRecordFailed,
                  dense: true,
                ),
              ],
            ),
            const SizedBox(height: 6),
            // 命令
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(pSmall),
              decoration: BoxDecoration(
                color: tc.bg,
                borderRadius: BorderRadius.circular(rXSmall),
                border: Border.all(color: tc.hairline),
              ),
              child: SelectableText(
                record.command,
                style: TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontFeatures: kTabularFigures,
                  fontSize: fMono,
                  color: tc.terminalGreen,
                ),
              ),
            ),
            // 详情折叠入口（WP1：默认折叠；展开态按 record.id 记在 _expandedIds）
            const SizedBox(height: 4),
            _buildDetailsToggle(record),
            if (expanded) _buildDetailsPanel(record),
            // 主机名 + 回滚按钮
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(Icons.dns_outlined, size: 10, color: tc.textMuted),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(hostName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: fMicro, color: tc.textMuted)),
                ),
                // 任务级入口：只在同一次任务的最新一条上出现，且任务不止一步。
                // 单步任务没必要多一个按钮 —— 下面的单条回滚就够了。
                if (taskGroup.isTaskHead && taskGroup.steps.length > 1)
                  TextButton.icon(
                    onPressed: () => _confirmTaskRollback(
                        taskGroup.steps, record.conversationId ?? record.id),
                    icon: const Icon(Icons.history_toggle_off, size: 14),
                    label: Text(
                      UiText.form('回滚本任务 {length} 步', 'Roll back this task ({length})', {'length': taskGroup.steps.length}),
                      style: const TextStyle(fontSize: fMicro),
                    ),
                    style: TextButton.styleFrom(
                      foregroundColor: tc.error,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                // 「撤销」按钮（WP2 / design §6.1）：可回滚 && 尚未成功撤销 &&
                // 原执行成功即显示 —— failed 允许重试；skippedUserModified 可手动
                // 撤销覆盖；skippedIrreversible 本身 !isRollbackable 自然不显示。
                if (record.isRollbackable &&
                    rollbackStatus != ChangeRollbackStatus.success &&
                    record.success)
                  TextButton.icon(
                    onPressed: () => _confirmRollback(record),
                    icon: const Icon(Icons.undo, size: 14),
                    label: Text(l10n.changeRecordRollbackButton,
                        style: const TextStyle(fontSize: fMicro)),
                    style: TextButton.styleFrom(
                      foregroundColor: tc.warn,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 0),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
              ],
            ),
            // WP2（design §6.1）：上次回滚失败原因补在卡片底部（主机/按钮行之后）
            if (rollbackStatus == ChangeRollbackStatus.failed &&
                rollbackError != null &&
                rollbackError.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  UiText.form('上次回滚失败：{rollbackError}', 'Last rollback failure: {rollbackError}', {'rollbackError': rollbackError}),
                  style: TextStyle(fontSize: fMicro, color: tc.error, height: 1.35),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 明细列表的行模型（WP2）：任务分隔头与记录卡混排在同一个懒加载列表里。
/// 由 [_ChangeRecordsPageState._buildLedgerRows] 按记录顺序生成。
sealed class _LedgerRow {
  const _LedgerRow();
}

/// 任务分隔头行（同一 taskId 只在首次出现处插一条）
class _TaskHeaderRow extends _LedgerRow {
  final String taskId;
  const _TaskHeaderRow(this.taskId);
}

/// 单条变更记录行（渲染为记录卡片）
class _RecordRow extends _LedgerRow {
  final ChangeRecord record;
  const _RecordRow(this.record);
}

/// 筛选菜单项（WP5 / design §6.4）
enum _FilterMenuAction { all, rollbackable, rollbackFailed, thisHost, byType }

/// 类型筛选对话框的返回值包装：区分「选了全部类型(type=null)」与「取消(整体为 null)」
class _TypeChoice {
  final ChangeType? type;
  const _TypeChoice(this.type);
}

/// 台账页筛选条件（WP5 / design §6.4）—— 不可变值对象。
///
/// 所有筛选维度（主机 / 类型 / 仅可撤销 / 仅回滚失败 / 关键字）只在这里维护，
/// [_ChangeRecordsPageState._loadRecords] 整份传给 [ChangeRecordService.hostSummaries]
/// （总览）或 [ChangeRecordService.query]（单主机分页），避免多个布尔字段各自
/// 漂移，也不再受 200 条截断影响。
@immutable
class _RecordFilter {
  final String? hostId;
  final ChangeType? type;
  final bool onlyRollbackable;
  final bool onlyRollbackFailed;
  final String keyword;

  const _RecordFilter({
    this.hostId,
    this.type,
    this.onlyRollbackable = false,
    this.onlyRollbackFailed = false,
    this.keyword = '',
  });

  /// 用于「是否有筛选生效」与相等比较：纯空白关键字视同没有搜索
  String get normalizedKeyword => keyword.trim();

  /// 是否有任何筛选条件（决定是否显示顶部筛选状态行）
  bool get hasAnyCondition =>
      hostId != null ||
      type != null ||
      onlyRollbackable ||
      onlyRollbackFailed ||
      normalizedKeyword.isNotEmpty;

  /// 保留其余条件，仅替换主机筛选（传 null 清除）
  _RecordFilter withHost(String? value) => _RecordFilter(
        hostId: value,
        type: type,
        onlyRollbackable: onlyRollbackable,
        onlyRollbackFailed: onlyRollbackFailed,
        keyword: keyword,
      );

  /// 保留其余条件，仅替换类型筛选（传 null 清除）
  _RecordFilter withType(ChangeType? value) => _RecordFilter(
        hostId: hostId,
        type: value,
        onlyRollbackable: onlyRollbackable,
        onlyRollbackFailed: onlyRollbackFailed,
        keyword: keyword,
      );

  /// 替换回滚状态筛选（仅可撤销 / 仅回滚失败，二者互斥）
  _RecordFilter withRollbackMode({
    required bool onlyRollbackable,
    required bool onlyRollbackFailed,
  }) =>
      _RecordFilter(
        hostId: hostId,
        type: type,
        onlyRollbackable: onlyRollbackable,
        onlyRollbackFailed: onlyRollbackFailed,
        keyword: keyword,
      );

  /// 保留其余条件，仅替换搜索关键字
  _RecordFilter withKeyword(String value) => _RecordFilter(
        hostId: hostId,
        type: type,
        onlyRollbackable: onlyRollbackable,
        onlyRollbackFailed: onlyRollbackFailed,
        keyword: value,
      );

  _RecordFilter withoutKeyword() => withKeyword('');

  @override
  bool operator ==(Object other) =>
      other is _RecordFilter &&
      other.hostId == hostId &&
      other.type == type &&
      other.onlyRollbackable == onlyRollbackable &&
      other.onlyRollbackFailed == onlyRollbackFailed &&
      other.normalizedKeyword == normalizedKeyword;

  @override
  int get hashCode => Object.hash(
      hostId, type, onlyRollbackable, onlyRollbackFailed, normalizedKeyword);
}
