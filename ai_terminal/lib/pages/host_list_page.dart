import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'dart:io';
import '../core/constants.dart';
import '../services/daos.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../l10n/app_localizations.dart';
import '../models/host_config.dart';
import '../providers/app_providers.dart';
import '../widgets/host_card.dart';
import '../widgets/logo_widget.dart';
import '../widgets/ssh_config_import_dialog.dart';
import '../core/app_toast.dart';
import '../widgets/host_drafts_badge_button.dart';

// v4：列表末尾「添加主机」虚线占位框——卡片级入口，52 高（≥40 触控目标）。
const double _kAddHostPlaceholderHeight = 52;
const double _kDashedDashLength = 6;
const double _kDashedGapLength = 4;

class HostListPage extends ConsumerStatefulWidget {
  const HostListPage({super.key});

  @override
  ConsumerState<HostListPage> createState() => _HostListPageState();
}

class _HostListPageState extends ConsumerState<HostListPage> {
  final _searchController = TextEditingController();
  String _searchQuery = '';
  // P1-4: 分组展开状态
  final Map<String, bool> _groupExpanded = {};

  @override
  void initState() {
    super.initState();
    _loadGroupExpandedState();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// P1-4: 加载分组展开状态
  void _loadGroupExpandedState() {
    try {
      final saved = SettingsDao.getCached('hostGroupExpanded');
      if (saved != null && saved is Map) {
        for (final entry in saved.entries) {
          _groupExpanded[entry.key.toString()] = entry.value as bool;
        }
      }
    } catch (_) {}
  }

  /// P1-4: 保存分组展开状态
  void _saveGroupExpandedState() {
    SettingsDao.set(
        'hostGroupExpanded', Map<String, bool>.from(_groupExpanded));
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    final hostsAsync = ref.watch(hostsProvider);

    return Scaffold(
      appBar: AppBar(
        title: const LogoWidget(type: LogoType.wordmark, iconSize: 24),
        actions: [
          IconButton(
            tooltip: UiText.t('主机记忆', 'Host memory'),
            icon: const Icon(Icons.psychology_outlined),
            onPressed: () => context.push('/host-memory'),
          ),
          // 连接草案：AI 起草、等待用户补凭据；有待处理时显示数量角标。
          const HostDraftsBadgeButton(),
          IconButton(
            tooltip: UiText.t('导入 SSH 配置', 'Import SSH config'),
            icon: const Icon(Icons.file_download_outlined),
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => const SshConfigImportDialog(),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: () => context.push('/host/edit'),
          ),
        ],
      ),
      body: Column(
        children: [
          // 搜索栏
          Padding(
            padding:
                const EdgeInsets.fromLTRB(pStandard, 0, pStandard, pStandard),
            child: TextField(
              controller: _searchController,
              onChanged: (value) => setState(() => _searchQuery = value),
              style: const TextStyle(fontSize: fBody),
              decoration: InputDecoration(
                hintText: l10n.hostListSearchHint,
                hintStyle: TextStyle(color: tc.textMuted),
                filled: true,
                // v4 InstrumentField 口径：canvas 底 + 1px line + r2；聚焦 1px run。
                fillColor: tc.inputFill,
                prefixIcon: Icon(Icons.search, color: tc.textSub, size: 18),
                suffixIcon: _searchQuery.isNotEmpty
                    ? IconButton(
                        icon: Icon(Icons.clear, color: tc.textSub, size: 16),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _searchQuery = '');
                        },
                      )
                    : null,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(rInput),
                  borderSide: BorderSide(color: tc.border, width: 1),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(rInput),
                  borderSide: BorderSide(color: tc.border, width: 1),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(rInput),
                  borderSide: BorderSide(color: tc.run, width: 1),
                ),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                isDense: true,
              ),
            ),
          ),
          // 主机列表
          Expanded(
            child: hostsAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, stack) => Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.error_outline, size: 48, color: tc.error),
                    const SizedBox(height: 16),
                    Text(l10n.hostListLoadFailed('$error'),
                        style: TextStyle(color: tc.textSub)),
                    const SizedBox(height: 16),
                    ElevatedButton(
                      onPressed: () =>
                          ref.read(hostsProvider.notifier).loadHosts(),
                      child: Text(l10n.retry),
                    ),
                  ],
                ),
              ),
              data: (hosts) {
                // 过滤：q 只算一次（原来每个字段重复小写化 4 次）
                final q = _searchQuery.toLowerCase();
                final filtered = _searchQuery.isEmpty
                    ? hosts
                    : hosts
                        .where((h) =>
                            h.name.toLowerCase().contains(q) ||
                            h.host.toLowerCase().contains(q) ||
                            h.username.toLowerCase().contains(q) ||
                            h.group.toLowerCase().contains(q))
                        .toList();

                if (filtered.isEmpty && hosts.isEmpty) {
                  return _buildEmptyState();
                }

                if (filtered.isEmpty && _searchQuery.isNotEmpty) {
                  return _buildNoSearchResults();
                }

                // 分组
                final grouped = <String, List<HostConfig>>{};
                for (final host in filtered) {
                  grouped.putIfAbsent(host.group, () => []).add(host);
                }

                final showAddPlaceholder = _searchQuery.isEmpty;
                return RefreshIndicator(
                  onRefresh: () => ref.read(hostsProvider.notifier).loadHosts(),
                  child: ListView.builder(
                    padding: const EdgeInsets.only(bottom: 80),
                    itemCount: grouped.length + (showAddPlaceholder ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index >= grouped.length) {
                        return _buildAddHostPlaceholder(tc);
                      }
                      final groupName = grouped.keys.elementAt(index);
                      final groupHosts = grouped[groupName]!;
                      return _buildGroupSection(groupName, groupHosts);
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
      // WP4：FAB 归位为真正的主操作「添加主机」。原来的 Icons.smart_toy
      // 打开四步文字提示，是屏幕上最显眼的按钮却什么都不做；AI 引导降级为
      // 空态里的文字入口（见 _buildEmptyState）。AppBar 的添加按钮保留：
      // 桌面端顺手点标题栏，手机端顺手点 FAB。
      floatingActionButton: FloatingActionButton(
        onPressed: () => context.push('/host/edit'),
        backgroundColor: tc.brand,
        tooltip: UiText.t('添加主机', 'Add host'),
        child: Icon(Icons.add, color: tc.onAccent),
      ),
    );
  }

  void _showTipDialog(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tc = ThemeColors.of(context);
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.lightbulb, color: tc.gold),
            const SizedBox(width: 8),
            Text(l10n.hostListAITipTitle),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.hostListAITipIntro),
            const SizedBox(height: 12),
            Text(l10n.hostListAITipStep1),
            const SizedBox(height: 8),
            Text(l10n.hostListAITipStep2),
            const SizedBox(height: 8),
            Text(l10n.hostListAITipStep3),
            const SizedBox(height: 12),
            Text(
              l10n.hostListAITipNote,
              style: TextStyle(color: tc.textMuted),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonGotIt),
          ),
        ],
      ),
    );
  }

  /// P1-4: 空状态重设计 - 情感化引导
  Widget _buildEmptyState() {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    return Center(
      // WP4：多了一行 AI 提示入口，内容变高；外层套可滚动视图，
      // 高度不足（如上下分屏）时滚动而不是溢出。内容放得下时仍居中。
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(pStandard * 2),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // 品牌化插图
            const LogoWidget(size: 80),
            const SizedBox(height: 24),
            Text(
              l10n.hostListNoServers,
              style: TextStyle(
                fontSize: fTitle,
                fontWeight: FontWeight.w600,
                color: tc.textMain,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              l10n.hostListAddFirstServer,
              style: TextStyle(
                fontSize: fBody,
                color: tc.textSub,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: () => context.push('/host/edit'),
              icon: const Icon(Icons.add),
              label: Text(l10n.addServer),
            ),
            // WP4：「AI 怎么用」的引导仍在，但不再占住主按钮。只在无主机
            // 空态给一行低权重文字入口，点开仍是原来的 _showTipDialog。
            // 不压 VisualDensity：保留 Material 默认命中高度，不为省 8px
            // 把手机上的触控目标缩到 40 以下。
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () => _showTipDialog(context),
              icon: const Icon(Icons.lightbulb_outline, size: 14),
              style: TextButton.styleFrom(
                foregroundColor: tc.textSub,
                // ButtonStyle.textStyle 会整份替换主题 labelLarge（那里带
                // kFontFamily），所以这里必须显式带上字体族，否则按钮文字
                // 回退到系统字体，和同屏其它文字不是一套字。
                textStyle: const TextStyle(
                    fontSize: fSmall, fontFamily: kFontFamily),
              ),
              label: Text(l10n.hostListAITipTitle),
            ),
          ],
        ),
      ),
    );
  }

  /// P1-4: 搜索无结果状态
  Widget _buildNoSearchResults() {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.search_off,
              size: 48, color: ThemeColors.of(context).textMuted),
          const SizedBox(height: 16),
          Text(
            l10n.hostListNoSearchResults,
            style: TextStyle(
              color: ThemeColors.of(context).textSub,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.hostListNoSearchResultsHint,
            style: TextStyle(
              color: ThemeColors.of(context).textMuted,
            ),
          ),
          const SizedBox(height: 16),
          TextButton.icon(
            onPressed: () {
              _searchController.clear();
              setState(() => _searchQuery = '');
            },
            icon: const Icon(Icons.clear),
            label: Text(l10n.hostListClearSearch),
          ),
        ],
      ),
    );
  }

  /// P1-4: 分组区域 - 支持展开/收起状态持久化
  Widget _buildGroupSection(String groupName, List<HostConfig> hosts) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    // 默认只展开"默认"分组
    final isExpanded =
        _groupExpanded.putIfAbsent(groupName, () => groupName == '默认');

    return Column(
      children: [
        // 分组标题栏
        InkWell(
          onTap: () {
            setState(() {
              _groupExpanded[groupName] = !isExpanded;
            });
            _saveGroupExpandedState();
          },
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: pStandard, vertical: 12),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: isExpanded ? 0.25 : 0,
                  duration: animFast,
                  child: Icon(
                    Icons.chevron_right,
                    color: tc.textSub,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.folder, color: tc.textSub, size: 18),
                const SizedBox(width: 8),
                Text(
                  groupName == '默认' ? l10n.hostDefaultGroup : groupName,
                  style: TextStyle(
                    fontSize: fBody,
                    fontWeight: FontWeight.w600,
                    color: ThemeColors.of(context).textMain,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: tc.runBg,
                    borderRadius: BorderRadius.circular(rXSmall),
                  ),
                  child: Text(
                    '${hosts.length}',
                    style: TextStyle(
                      color: tc.run,
                      fontSize: fMicro,
                      fontWeight: FontWeight.w600,
                      fontFamily: kMonoFontFamily,
                      fontFamilyFallback: kMonoFontFallback,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        // 分组内容
        AnimatedCrossFade(
          firstChild: Column(
            children:
                hosts.map((host) => _buildSwipeableHostCard(host)).toList(),
          ),
          secondChild: const SizedBox.shrink(),
          crossFadeState:
              isExpanded ? CrossFadeState.showFirst : CrossFadeState.showSecond,
          duration: animNormal,
        ),
      ],
    );
  }

  /// 移动端左滑快捷操作（编辑/删除），桌面端直接 HostCard
  Widget _buildSwipeableHostCard(HostConfig host) {
    final tc = ThemeColors.of(context);
    final isMobile = Platform.isAndroid || Platform.isIOS;

    if (!isMobile) {
      // 桌面端：直接 HostCard，右键菜单已内置
      return HostCard(
        host: host,
        onTap: () => context.push('/terminal/${host.id}'),
        onEdit: () => context.push('/host/edit/${host.id}'),
        onDelete: () => _showDeleteDialog(host),
      );
    }

    // 移动端：左滑显示快捷操作
    return Dismissible(
      key: ValueKey(host.id),
      direction: DismissDirection.endToStart, // 仅左滑
      confirmDismiss: (direction) async => false, // 不自动消失，只显示操作
      background: Container(
        margin: const EdgeInsets.symmetric(
            horizontal: pStandard, vertical: pCompact / 2),
        padding: const EdgeInsets.only(right: pStandard),
        decoration: BoxDecoration(
          color: tc.runBg,
          borderRadius: BorderRadius.circular(rCard),
        ),
        alignment: Alignment.centerRight,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.edit_outlined, color: tc.run, size: 20),
            const SizedBox(width: 12),
            Icon(Icons.delete_outline, color: tc.error, size: 20),
          ],
        ),
      ),
      // 滑动触发时弹出操作菜单
      onDismissed: (_) {}, // confirmDismiss 返回 false，不会触发
      onUpdate: (details) {
        if (details.reached && !details.previousReached) {
          // 滑动到达阈值时弹出底部操作菜单
          _showSwipeActionSheet(host);
        }
      },
      child: HostCard(
        host: host,
        onTap: () => context.push('/terminal/${host.id}'),
        onEdit: () => context.push('/host/edit/${host.id}'),
        onDelete: () => _showDeleteDialog(host),
      ),
    );
  }

  /// 左滑后弹出的底部操作菜单
  void _showSwipeActionSheet(HostConfig host) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    showModalBottomSheet(
      context: context,
      backgroundColor: tc.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(rLarge)),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 拖拽指示条
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.symmetric(vertical: 12),
              decoration: BoxDecoration(
                color: tc.textMuted.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // 主机名称
            Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: pStandard, vertical: 8),
              child: Text(
                host.name,
                style: TextStyle(
                    fontSize: fBody,
                    fontWeight: FontWeight.w600,
                    color: tc.textMain),
              ),
            ),
            const Divider(height: 1),
            // 连接终端
            ListTile(
              leading: Icon(Icons.terminal, color: tc.brand),
              title: Text(l10n.hostListConnectTerminal),
              onTap: () {
                Navigator.pop(context);
                this.context.push('/terminal/${host.id}');
              },
            ),
            // SFTP
            ListTile(
              leading: Icon(Icons.folder_open, color: tc.brand),
              title: const Text('SFTP'),
              onTap: () {
                Navigator.pop(context);
                this.context.push('/sftp/${host.id}');
              },
            ),
            // 编辑
            ListTile(
              leading: Icon(Icons.edit_outlined, color: tc.brand),
              title: Text(l10n.hostListEditConfig),
              onTap: () {
                Navigator.pop(context);
                this.context.push('/host/edit/${host.id}');
              },
            ),
            // 删除
            ListTile(
              leading: Icon(Icons.delete_outline, color: tc.error),
              title: Text(l10n.delete, style: TextStyle(color: tc.error)),
              onTap: () {
                Navigator.pop(context);
                _showDeleteDialog(host);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// v4：列表末尾「添加主机」占位虚线框（s1 底 + 1px 虚线 line，方角 rCard）。
  Widget _buildAddHostPlaceholder(ThemeColors tc) {
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: pStandard, vertical: pCompact / 2),
      child: Material(
        color: tc.card,
        borderRadius: BorderRadius.circular(rCard),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => context.push('/host/edit'),
          child: CustomPaint(
            painter: _DashedBorderPainter(color: tc.border),
            child: SizedBox(
              height: _kAddHostPlaceholderHeight,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.add, size: 18, color: tc.run),
                  const SizedBox(width: pSmall),
                  Text(
                    UiText.t('添加主机', 'Add host'),
                    style: TextStyle(
                      fontSize: fSmall,
                      fontWeight: FontWeight.w500,
                      color: tc.run,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showDeleteDialog(HostConfig host) {
    final tc = ThemeColors.of(context);
    final l10n = AppLocalizations.of(context)!;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.hostListDeleteServer),
        content: Text(l10n.hostListDeleteConfirm(host.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.pop(context);
              try {
                // 级联删除（库内归属数据事务 + 全部 type 凭据 + 缓存刷新）统一走
                // HostDeletionService，不能在 UI 里另行删凭据（会被漏掉/重复删）。
                final ok =
                    await ref.read(hostsProvider.notifier).deleteHost(host.id);
                if (context.mounted) {
                  showTopSnackBar(
                    context,
                    SnackBar(
                      content: Text(ok
                          ? l10n.hostListDeleteSuccess
                          : UiText.t(
                              '主机已删除，但凭据或部分数据清理失败，请检查日志并手动清理',
                              'Host deleted, but credentials or some data could '
                                  'not be cleared. Check the log and clean up '
                                  'manually.')),
                    ),
                  );
                }
              } catch (e) {
                // 数据库事务失败会抛：不能显示「删除成功」，必须让用户看到失败。
                if (context.mounted) {
                  showTopSnackBar(
                    context,
                    SnackBar(
                      content: Text(UiText.form('删除失败: {error}', 'Delete failed: {error}', {'error': e})),
                    ),
                  );
                }
              }
            },
            style: ElevatedButton.styleFrom(backgroundColor: tc.error),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
  }
}


/// 添加主机占位框的虚线边框（圆角矩形轨迹，6/4 段长）。
class _DashedBorderPainter extends CustomPainter {
  final Color color;

  const _DashedBorderPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(
        Offset.zero & size,
        const Radius.circular(rCard),
      ));
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = (distance + _kDashedDashLength).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + _kDashedGapLength;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter oldDelegate) =>
      oldDelegate.color != color;
}
