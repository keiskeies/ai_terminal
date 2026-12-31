import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:path/path.dart' as p;
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../providers/app_providers.dart';
import '../services/sftp_controller.dart';
import '../services/sftp_service.dart';
import '../core/app_toast.dart';
import '../core/route_observer.dart';
import '../core/l10n_holder.dart';
import 'sftp_file_row.dart';

// ===== SFTP 头部工具栏尺寸 =====
// 桌面保持紧凑密度（设计稿 .sftp-act 26×26 的桌面微调版），手机按触控下限放大。
/// 头部操作按钮边长：桌面 28（原 26，随 16px 图标中心对齐略放宽 1px 边距）。
const double kSftpHeaderActSizeDesktop = 28;
/// 头部操作按钮边长：手机 36（触控目标 ≥36，见设计稿 WP5b/WP6）。
const double kSftpHeaderActSizeMobile = 36;
/// 工具栏高：桌面 36（按钮 28 + 上下各 4），手机 44（按钮 36 + 上下各 4）。
const double kSftpToolbarHeightDesktop = 36;
const double kSftpToolbarHeightMobile = 44;

// ===== SFTP 路径栏尺寸（WP5b）=====
// 桌面保持原值（30 高 / 22×22 图标按钮），像素级不变；手机复用上面的
// 工具栏档位（高度 kSftpToolbarHeightMobile、命中区 kSftpHeaderActSizeMobile），
// 不再新增单独的魔法数。
/// 路径栏高度（桌面）：原值 30，仅够 22 的整排图标按钮垂直居中。
const double kSftpPathBarHeightDesktop = 30;
/// 路径栏图标按钮命中区（桌面）：原值 22，紧贴返回按钮的紧凑密度。
const double kSftpPathBarActSizeDesktop = 22;

/// 可复用的 SFTP 面板组件，既可用于独立页面也可嵌入终端右侧
class SftpPanel extends ConsumerStatefulWidget {
  final String hostId;
  final VoidCallback? onClose; // 嵌入模式下的关闭回调
  final bool embedded; // 是否嵌入模式（无 AppBar）

  /// 打开后直接定位到的远端目录（终端右键「在 SFTP 中定位」）
  final String? initialPath;

  /// 桌面拖拽上传开关。DropTarget 监听全局事件，Offstage 保活的隐藏面板
  /// 必须关掉，否则拖放会命中不可见的兄弟 tab 面板。
  final bool dropEnabled;

  const SftpPanel({
    super.key,
    required this.hostId,
    this.onClose,
    this.embedded = false,
    this.initialPath,
    this.dropEnabled = true,
  });

  @override
  ConsumerState<SftpPanel> createState() => _SftpPanelState();
}

class _SftpPanelState extends ConsumerState<SftpPanel> with RouteAware {
  // desktop_drop 仅桌面平台有插件实现；移动端直接不构建 DropTarget
  static final bool _dropSupported =
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  // 手机形态判定（与 _dropSupported 同一静态先例）：决定行高与工具栏触控尺寸。
  // 注意 flutter test 跑在桌面宿主上恒为 false，手机分支由 SftpFileRow 的
  // mobile 参数在 widget 测试里单独覆盖。
  static final bool _isMobile = Platform.isAndroid || Platform.isIOS;

  double get _toolbarHeight =>
      _isMobile ? kSftpToolbarHeightMobile : kSftpToolbarHeightDesktop;
  double get _headerActSize =>
      _isMobile ? kSftpHeaderActSizeMobile : kSftpHeaderActSizeDesktop;

  late final SftpController _controller;

  // 路径输入模式（纯 UI 状态）
  bool _isPathEditing = false;
  final _pathController = TextEditingController();
  final _pathFocusNode = FocusNode();

  // 拖拽上传：drag 悬停高亮 + 路由覆盖判定（弹层/编辑页在上时不接拖放）
  bool _dragging = false;

  /// 文件行 hover 下标（设计稿 .sftp-row:hover 的行块高亮）
  int _hoveredFileIndex = -1;

  /// 头部操作按钮 hover 标识（设计稿 .sftp-act:hover）
  String? _hoveredHeaderAct;
  bool _routeCovered = false;
  Route? _subscribedRoute;

  @override
  void initState() {
    super.initState();
    _controller = SftpController();
    _controller.addListener(_onChanged);
    _connect();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_dropSupported) return;
    final route = ModalRoute.of(context);
    if (route is PageRoute && route != _subscribedRoute) {
      if (_subscribedRoute != null) appRouteObserver.unsubscribe(this);
      _subscribedRoute = route;
      appRouteObserver.subscribe(this, route);
    }
  }

  @override
  void didPushNext() {
    // 弹层/新页面盖住面板时禁用 DropTarget：拖放不应打到被遮挡的面板
    if (mounted) setState(() => _routeCovered = true);
  }

  @override
  void didPopNext() {
    if (mounted) setState(() => _routeCovered = false);
  }

  @override
  void dispose() {
    if (_subscribedRoute != null) appRouteObserver.unsubscribe(this);
    _controller.removeListener(_onChanged);
    _pathController.dispose();
    _pathFocusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _connect() async {
    final host = ref.read(hostsProvider.notifier).getHostById(widget.hostId);
    if (host == null) {
      _controller.setError(UiText.t('主机不存在', 'Host not found'));
      return;
    }
    await _controller.connectAndLoad(host);
    final initial = widget.initialPath;
    if (initial != null && initial.isNotEmpty && mounted) {
      await _controller.navigateTo(initial);
    }
  }

  /// 退出路径编辑态，恢复面包屑展示。
  void _cancelPathEditing() {
    if (!_isPathEditing) return;
    _pathFocusNode.unfocus();
    setState(() => _isPathEditing = false);
  }

  /// 路径栏返回：编辑中先退出编辑（丢弃未提交文本，停留在当前目录），
  /// 回到浏览态后下一次点返回才执行真正的目录回退。
  /// 曾经返回键只调 goBack、不清 _isPathEditing，编辑框会卡在路径栏上，
  /// 只有回车提交才能退出。
  void _onPathBack() {
    if (_isPathEditing) {
      _cancelPathEditing();
      return;
    }
    _controller.goBack();
  }

  void _submitPath() {
    final path = _pathController.text.trim();
    if (path.isEmpty) {
      // 空串提交等同放弃编辑，否则空输入会让编辑框永久留在路径栏。
      _cancelPathEditing();
      return;
    }
    _pathFocusNode.unfocus();
    setState(() => _isPathEditing = false);
    _controller.navigateTo(path);
  }

  void _startPathEditing() {
    _pathController.text = _controller.currentPath;
    setState(() => _isPathEditing = true);
    Future.delayed(const Duration(milliseconds: 50), () {
      // 50ms 内面板可能已被关闭或已退出编辑；dispose 后 FocusNode 已释放，
      // 直接 requestFocus 会抛异常（R8 防御式编码）。
      if (!mounted || !_isPathEditing) return;
      _pathFocusNode.requestFocus();
    });
  }

  void _showEntryActions(SftpEntry entry) {
    final tc = ThemeColors.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).cardColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(rLarge)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  Icon(
                    entry.isDirectory ? Icons.folder : Icons.insert_drive_file,
                    color: entry.isDirectory ? tc.warn : tc.brand,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      entry.name,
                      style: const TextStyle(
                          fontWeight: FontWeight.w500, fontSize: fSmall),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            if (entry.isDirectory)
              _actionTile(context, Icons.folder_open, UiText.t('打开', 'Open'),
                  () {
                Navigator.pop(ctx);
                _controller.navigateTo(entry.path);
              }),
            if (!entry.isDirectory)
              _actionTile(
                  context, Icons.download, UiText.t('下载到本地', 'Download'), () {
                Navigator.pop(ctx);
                _downloadFile(entry);
              }),
            if (!entry.isDirectory)
              _actionTile(
                  context, Icons.visibility, UiText.t('预览内容', 'Preview'), () {
                Navigator.pop(ctx);
                _editOrPreviewFile(entry, readOnly: true);
              }),
            if (!entry.isDirectory)
              _actionTile(context, Icons.edit_outlined, UiText.t('编辑', 'Edit'),
                  () {
                Navigator.pop(ctx);
                _editOrPreviewFile(entry, readOnly: false);
              }),
            _actionTile(context, Icons.drive_file_rename_outline,
                UiText.t('重命名', 'Rename'), () {
              Navigator.pop(ctx);
              _renameEntry(entry);
            }),
            _actionTile(
              context,
              Icons.delete,
              entry.isDirectory
                  ? UiText.t('删除目录', 'Delete folder')
                  : UiText.t('删除文件', 'Delete file'),
              () {
                Navigator.pop(ctx);
                _deleteEntry(entry);
              },
              color: tc.error,
            ),
          ],
        ),
      ),
    );
  }

  Widget _actionTile(
      BuildContext context, IconData icon, String label, VoidCallback onTap,
      {Color? color}) {
    final tc = ThemeColors.of(context);
    return ListTile(
      dense: true,
      leading: Icon(icon, color: color ?? tc.textSub, size: 18),
      title: Text(label, style: TextStyle(color: color, fontSize: fSmall)),
      onTap: onTap,
    );
  }

  Future<void> _downloadFile(SftpEntry entry) async {
    final tc = ThemeColors.of(context);
    try {
      await _controller.downloadFile(entry);
      if (mounted) {
        // 与 controller 内下载路径保持一致（系统临时目录）
        final localPath = '${Directory.systemTemp.path}/${entry.name}';
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(L10n.str.ut_e42173cc90(localPath)),
            duration: const Duration(seconds: 3),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(L10n.str.ut_7a77df19f2(e)),
            backgroundColor: tc.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  /// 预览或编辑远程文件
  Future<void> _editOrPreviewFile(SftpEntry entry,
      {bool readOnly = false}) async {
    final tc = ThemeColors.of(context);
    // 先加载文件内容
    String? content;
    try {
      content = await _controller.readFile(entry.path);
    } catch (e) {
      if (mounted) {
        showTopSnackBar(
          context,
          SnackBar(
              content: Text(L10n.str.ut_9c9db79438(e)),
              backgroundColor: tc.error),
        );
      }
      return;
    }

    if (!mounted) return;

    final controller = TextEditingController(text: content);
    bool hasModified = false;

    await showDialog(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              backgroundColor: DialogTheme.of(context).backgroundColor,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(rLarge)),
              titlePadding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              contentPadding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              title: Row(
                children: [
                  Icon(Icons.insert_drive_file, size: 14, color: tc.brand),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      entry.name,
                      style: const TextStyle(fontSize: fSmall),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (readOnly)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: tc.textMuted.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(rXSmall),
                      ),
                      child: Text(UiText.t('只读', 'Read-only'),
                          style:
                              TextStyle(fontSize: fMini, color: tc.textMuted)),
                    ),
                  if (!readOnly && hasModified)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: tc.warnBg,
                        border: Border.all(color: tc.warnLine),
                        borderRadius: BorderRadius.circular(rXSmall),
                      ),
                      child: Text(UiText.t('已修改', 'Modified'),
                          style: TextStyle(fontSize: fMini, color: tc.warn)),
                    ),
                ],
              ),
              content: SizedBox(
                width: MediaQuery.sizeOf(context).width * 0.7,
                height: MediaQuery.sizeOf(context).height * 0.55,
                child: Container(
                  decoration: BoxDecoration(
                    color: tc.bg,
                    borderRadius: BorderRadius.circular(rSmall),
                    border: Border.all(color: tc.border),
                  ),
                  padding: const EdgeInsets.all(6),
                  child: TextField(
                    controller: controller,
                    maxLines: null,
                    expands: true,
                    readOnly: readOnly,
                    // 显式关掉填充：编辑器直接坐在下面 tc.bg 的容器上，
                    // 不吃 inputDecorationTheme 的 filled + 边框（暗色下曾是
                    // cBgLight 白底，整块读不出来；主题已修，这里仍不依赖它）。
                    style: TextStyle(
                      fontFamily: kMonoFontFamily,
                      fontFamilyFallback: kMonoFontFallback,
                      fontSize: fMono,
                      color: tc.terminalGreen,
                    ),
                    cursorColor: tc.run,
                    decoration: const InputDecoration(
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      disabledBorder: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                    ),
                    onChanged: (_) {
                      if (!hasModified) {
                        setDialogState(() => hasModified = true);
                      }
                    },
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(UiText.t('关闭', 'Close')),
                ),
                if (!readOnly)
                  ElevatedButton(
                    onPressed: hasModified
                        ? () async {
                            try {
                              await _controller.writeFile(
                                  entry.path, controller.text);
                              if (ctx.mounted) {
                                Navigator.pop(ctx);
                                showTopSnackBar(
                                  ctx,
                                  SnackBar(
                                    content: Text(UiText.t('已保存', 'Saved')),
                                    duration: const Duration(seconds: 2),
                                    behavior: SnackBarBehavior.floating,
                                  ),
                                );
                              }
                            } catch (e) {
                              if (ctx.mounted) {
                                showTopSnackBar(
                                  ctx,
                                  SnackBar(
                                      content: Text(L10n.str.ut_5fe0b81932(e)),
                                      backgroundColor: tc.error),
                                );
                              }
                            }
                          }
                        : null,
                    child: Text(UiText.t('保存', 'Save')),
                  ),
              ],
            );
          },
        );
      },
    );
    controller.dispose();
  }

  Future<void> _renameEntry(SftpEntry entry) async {
    final tc = ThemeColors.of(context);
    final controller = TextEditingController(text: entry.name);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DialogTheme.of(context).backgroundColor,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(UiText.t('重命名', 'Rename'),
            style: const TextStyle(fontSize: fSmall)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(fontSize: fSmall),
          decoration: InputDecoration(
              labelText: UiText.t('新名称', 'New name'), isDense: true),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(UiText.t('确定', 'OK')),
          ),
        ],
      ),
    );

    if (confirmed == true && controller.text.isNotEmpty) {
      try {
        await _controller.renameEntry(entry, controller.text);
      } catch (e) {
        if (mounted) {
          showTopSnackBar(
            context,
            SnackBar(
                content: Text(L10n.str.ut_6f2c34a667(e)),
                backgroundColor: tc.error),
          );
        }
      }
    }
  }

  Future<void> _deleteEntry(SftpEntry entry) async {
    final tc = ThemeColors.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DialogTheme.of(context).backgroundColor,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(UiText.t('确认删除', 'Confirm delete'),
            style: TextStyle(color: tc.error, fontSize: fSmall)),
        content: Text(
            UiText.form('确定删除 "{name}" 吗？此操作不可恢复。', 'Delete "{name}"? This cannot be undone.', {'name': entry.name}),
            style: const TextStyle(fontSize: fSmall)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: tc.error),
            child: Text(UiText.t('删除', 'Delete')),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        await _controller.deleteEntry(entry);
      } catch (e) {
        if (mounted) {
          showTopSnackBar(
            context,
            SnackBar(
                content: Text(L10n.str.ut_cf4419589b(e)),
                backgroundColor: tc.error),
          );
        }
      }
    }
  }

  Future<void> _uploadFiles() async {
    final tc = ThemeColors.of(context);
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(allowMultiple: true);
    } catch (e) {
      if (mounted) {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(L10n.str.ut_c3b890cd74(e)),
            backgroundColor: tc.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    if (result == null || result.files.isEmpty) return;

    for (final file in result.files) {
      final localPath = file.path;
      if (localPath == null) continue;

      final fileName = p.basename(localPath);
      // 手动拼接远程路径，避免 p.join 在不同平台行为差异
      final remotePath = _controller.currentPath == '/'
          ? '/$fileName'
          : '${_controller.currentPath}/$fileName';

      try {
        await _controller.uploadFile(localPath, remotePath);
        if (mounted) {
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(L10n.str.ut_3f446bd9fe(fileName)),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      } catch (e) {
        if (mounted) {
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(L10n.str.ut_9e12df0a1f(fileName, e)),
              backgroundColor: tc.error,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    }

    if (mounted) {
      await _controller.loadDirectory(_controller.currentPath);
    }
  }

  void _showCreateDirectoryDialog() {
    final tc = ThemeColors.of(context);
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DialogTheme.of(context).backgroundColor,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rLarge)),
        title: Text(UiText.t('新建目录', 'New folder'),
            style: const TextStyle(fontSize: fSmall)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(fontSize: fSmall),
          decoration: InputDecoration(
              labelText: UiText.t('目录名称', 'Folder name'), isDense: true),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(UiText.t('取消', 'Cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              if (controller.text.isEmpty) return;
              Navigator.pop(ctx);
              try {
                await _controller.createDirectory(controller.text);
              } catch (e) {
                if (mounted) {
                  showTopSnackBar(
                    context,
                    SnackBar(
                        content: Text(L10n.str.ut_e89a046c8b(e)),
                        backgroundColor: tc.error),
                  );
                }
              }
            },
            child: Text(UiText.t('创建', 'Create')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final panel = Container(
      decoration: BoxDecoration(
        // 设计稿 .sftp-panel 与 AI 面板同底（--m-elev = cardElevated）。
        // 嵌入终端页时左侧分隔线由 `_panelDivider` 画在面板紧邻处，这里再画
        // 一条会成双线；独立页面（sftp_page）没有分隔条，保留左描边。
        color: tc.cardElevated,
        border: widget.embedded
            ? null
            : Border(left: BorderSide(color: tc.border, width: 1)),
      ),
      child: Stack(
        children: [
          Column(
            children: [
              // 顶部工具栏
              _buildToolbar(tc),
              // 路径栏
              _buildPathBar(tc),
              // 文件列表
              Expanded(child: _buildBody()),
              // 计数页脚（设计稿 .sftp-foot）
              if (_controller.isConnected) _buildFoot(tc),
              // 传输进度条
              if (_controller.isTransferring) _buildTransferProgress(),
            ],
          ),
          // 拖拽悬停提示
          if (_dragging)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  color: tc.runBg,
                  alignment: Alignment.center,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: tc.card,
                      borderRadius: BorderRadius.circular(rInput),
                      border: Border.all(color: tc.runLine),
                    ),
                    child: Text(
                      UiText.t(
                          '松开以上传到当前目录', 'Drop to upload to the current folder'),
                      style: TextStyle(fontSize: fSmall, color: tc.run),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    if (!_dropSupported) return panel;
    // 隐藏面板（Offstage 兄弟 tab）与被弹层遮挡时都不接拖放：
    // desktop_drop 是全局监听，bounds 判定拦不住看不见的目标
    return DropTarget(
      enable: widget.dropEnabled && !_routeCovered,
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (details) {
        setState(() => _dragging = false);
        _handleDrop(details);
      },
      child: panel,
    );
  }

  Future<void> _handleDrop(DropDoneDetails details) async {
    final tc = ThemeColors.of(context);
    if (_controller.isConnecting || _controller.error != null) return;
    final base = _controller.currentPath;
    var uploaded = 0;
    var failed = 0;
    for (final item in details.files) {
      final path = item.path;
      if (path.isEmpty) continue;
      final name = p.basename(path);
      if (name.isEmpty) continue;
      final remotePath = base == '/' ? '/$name' : '$base/$name';
      try {
        if (await Directory(path).exists()) {
          await _controller.uploadDirectory(path, remotePath);
        } else {
          await _controller.uploadFile(path, remotePath);
        }
        uploaded++;
      } catch (e) {
        failed++;
        if (mounted) {
          showTopSnackBar(
            context,
            SnackBar(
              content: Text(L10n.str.ut_6c61736431(name, e)),
              backgroundColor: tc.error,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    }
    if (!mounted) return;
    if (uploaded > 0) {
      showTopSnackBar(
        context,
        SnackBar(
          content: Text(UiText.form(
              '拖拽上传完成: {uploaded} 项{failedSuffix}',
              'Drop upload complete: {uploaded} item(s){failedSuffix}',
              {
                'uploaded': uploaded,
                'failedSuffix': failed > 0
                    ? (UiText.zh ? '，失败 $failed 项' : ', $failed failed')
                    : '',
              })),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
    if (uploaded > 0 || failed > 0) {
      await _controller.loadDirectory(_controller.currentPath);
    }
  }

  Widget _buildToolbar(ThemeColors tc) {
    final actSize = _headerActSize;
    return Container(
      height: _toolbarHeight,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tc.hairline)),
      ),
      child: Row(
        children: [
          Text(
            'SFTP',
            style: TextStyle(
                fontSize: fMicro,
                fontWeight: FontWeight.w600,
                letterSpacing: fMicro * kTrackingCaption,
                color: tc.run),
          ),
          if (_controller.hostName != null) ...[
            const SizedBox(width: 6),
            // 主机名做成胶囊（设计稿 .sftp-host）：面板可以开多个，标题行
            // 要一眼分清是哪个主机的。
            //
            // 宽度预算（320 宽嵌入面板，按钮放大后）：
            // 内宽 = 320 − 1(左边框) − 16(左右 padding) = 303；
            // 固定项 = SFTP 29 + 间距 6 + 排序 28 + 4 个按钮 4×28 + 3 个间距 12 = 187，
            // 胶囊最多只能拿 116（旧 maxWidth 140 在长主机名下会直接溢出 Row）。
            // 用 Expanded + Align 让胶囊按剩余宽度收缩并以 140 封顶，窄面板不再溢出。
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  constraints: const BoxConstraints(maxWidth: 140),
                  decoration: BoxDecoration(
                    // v4：徽标/胶囊方角 rXSmall，rFull 只留给真正的圆（状态点/头像）。
                    borderRadius: BorderRadius.circular(rXSmall),
                    border: Border.all(color: tc.border),
                  ),
                  child: Text(
                    _controller.hostName!,
                    style: TextStyle(fontSize: fMicro, color: tc.textSub),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
                ),
              ),
            ),
          ] else
            const Spacer(),
          // 排序按钮
          //
          // 注意：PopupMenuButton.constraints 在 Flutter 里是「弹出菜单」的尺寸约束，
          // 不是按钮本身（旧代码传 minWidth/minHeight 26 实际只压了菜单）。
          // 按钮边长走 style / iconSize，与 5 个头部操作按钮同尺寸。
          PopupMenuButton<String>(
            icon: Icon(Icons.sort,
                size: 16,
                color: _controller.isConnected ? tc.textSub : tc.textMuted),
            tooltip: UiText.t('排序', 'Sort'),
            iconSize: 16,
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(
              minimumSize: Size(actSize, actSize),
              maximumSize: Size(actSize, actSize),
              padding: EdgeInsets.zero,
              // 尺寸已显式给定，关掉 M3 的 48dp 外扩垫片以免撑出工具栏
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(rSmall)),
            ),
            onSelected: _controller.toggleSort,
            // 菜单自身的尺寸约束（不是按钮）：跟随按钮尺寸，保持原约束语义
            constraints: BoxConstraints(minWidth: actSize, minHeight: actSize),
            itemBuilder: (ctx) => [
              PopupMenuItem(
                value: SftpSortFields.name,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(UiText.t('名称', 'Name'),
                        style: const TextStyle(fontSize: fSmall)),
                    if (_controller.sortBy == SftpSortFields.name) ...[
                      const SizedBox(width: 4),
                      Icon(
                          _controller.sortAsc
                              ? Icons.arrow_upward
                              : Icons.arrow_downward,
                          size: 12,
                          color: tc.brand),
                    ],
                  ],
                ),
              ),
              PopupMenuItem(
                value: SftpSortFields.size,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(UiText.t('大小', 'Size'),
                        style: const TextStyle(fontSize: fSmall)),
                    if (_controller.sortBy == SftpSortFields.size) ...[
                      const SizedBox(width: 4),
                      Icon(
                          _controller.sortAsc
                              ? Icons.arrow_upward
                              : Icons.arrow_downward,
                          size: 12,
                          color: tc.brand),
                    ],
                  ],
                ),
              ),
              PopupMenuItem(
                value: SftpSortFields.modified,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(UiText.t('修改时间', 'Modified'),
                        style: const TextStyle(fontSize: fSmall)),
                    if (_controller.sortBy == SftpSortFields.modified) ...[
                      const SizedBox(width: 4),
                      Icon(
                          _controller.sortAsc
                              ? Icons.arrow_upward
                              : Icons.arrow_downward,
                          size: 12,
                          color: tc.brand),
                    ],
                  ],
                ),
              ),
            ],
          ),
          _headerActButton(tc,
              id: 'upload',
              icon: Icons.upload_file,
              tooltip: UiText.t('上传', 'Upload'),
              onPressed: _controller.isConnected ? _uploadFiles : null),
          const SizedBox(width: 4),
          _headerActButton(tc,
              id: 'mkdir',
              icon: Icons.create_new_folder_outlined,
              tooltip: UiText.t('新建目录', 'New folder'),
              onPressed:
                  _controller.isConnected ? _showCreateDirectoryDialog : null),
          const SizedBox(width: 4),
          _headerActButton(tc,
              id: 'refresh',
              icon: Icons.refresh,
              tooltip: UiText.t('刷新', 'Refresh'),
              onPressed: _controller.isConnected
                  ? () => _controller.loadDirectory(_controller.currentPath)
                  : null),
          if (widget.onClose != null) ...[
            const SizedBox(width: 4),
            _headerActButton(tc,
                id: 'close',
                icon: Icons.close,
                tooltip: UiText.t('关闭', 'Close'),
                onPressed: widget.onClose),
          ],
        ],
      ),
    );
  }

  /// 头部操作按钮（设计稿 .sftp-act）：圆角块，surface 底色 + 透明边框，
  /// hover 时边框显现、图标提亮到正文色。
  ///
  /// 尺寸：桌面 28×28（原 26），手机 36×36（kSftpHeaderActSize* 见文件顶部）。
  Widget _headerActButton(
    ThemeColors tc, {
    required String id,
    required IconData icon,
    required String tooltip,
    VoidCallback? onPressed,
  }) {
    final enabled = onPressed != null;
    final isHovered = enabled && _hoveredHeaderAct == id;
    return Tooltip(
      message: tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: enabled ? (_) => setState(() => _hoveredHeaderAct = id) : null,
        onExit: enabled
            ? (_) {
                if (_hoveredHeaderAct == id) {
                  setState(() => _hoveredHeaderAct = null);
                }
              }
            : null,
        child: GestureDetector(
          onTap: onPressed,
          child: Container(
            width: _headerActSize,
            height: _headerActSize,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tc.surface,
              borderRadius: BorderRadius.circular(rSmall),
              border: Border.all(
                color: isHovered ? tc.border : Colors.transparent,
              ),
            ),
            child: Icon(icon,
                size: 16,
                color: !enabled
                    ? tc.textMuted
                    : (isHovered ? tc.textMain : tc.textSub)),
          ),
        ),
      ),
    );
  }

  Widget _buildPathBar(ThemeColors tc) {
    // 手机：整条路径栏抬到工具栏同高（44），图标按钮命中区 36（与头部按钮
    // 同档）；桌面保持 30 高 / 22×22，像素与改前一致（WP5b）。
    final barHeight =
        _isMobile ? kSftpToolbarHeightMobile : kSftpPathBarHeightDesktop;
    final actSize =
        _isMobile ? kSftpHeaderActSizeMobile : kSftpPathBarActSizeDesktop;
    return Container(
      height: barHeight,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      color: tc.card,
      child: Row(
        children: [
          // 返回按钮：编辑态下点击退出编辑（恢复面包屑），否则目录回退。
          // 可用条件 = 编辑中 或 有历史；纯顶层目录（无历史）非编辑态仍置灰。
          Builder(builder: (context) {
            final canBack = _isPathEditing || _controller.pathHistory.isNotEmpty;
            return IconButton(
              icon: Icon(Icons.arrow_back,
                  size: _isMobile ? 16 : 14,
                  color: canBack ? tc.brand : tc.textMuted),
              onPressed: canBack ? _onPathBack : null,
              tooltip: _isPathEditing
                  ? UiText.t('退出编辑', 'Exit editing')
                  : UiText.t('返回上级', 'Back to parent folder'),
              padding: EdgeInsets.zero,
              constraints:
                  BoxConstraints(minWidth: actSize, minHeight: actSize),
            );
          }),
          // 路径紧贴返回按钮
          Expanded(
            child: _isPathEditing ? _buildPathInput() : _buildBreadcrumbPath(),
          ),
          // 编辑路径按钮
          if (!_isPathEditing)
            IconButton(
              icon: Icon(Icons.edit_outlined,
                  size: _isMobile ? 16 : 13, color: tc.textMuted),
              onPressed: _startPathEditing,
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(minWidth: actSize, minHeight: actSize),
              tooltip: UiText.t('输入路径', 'Enter path'),
            ),
          // 根目录按钮（右侧）
          IconButton(
            icon: Icon(Icons.home_outlined,
                size: _isMobile ? 16 : 14, color: tc.brand),
            onPressed: () => _controller.navigateTo('/'),
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(minWidth: actSize, minHeight: actSize),
            tooltip: UiText.t('根目录', 'Root folder'),
          ),
        ],
      ),
    );
  }

  Widget _buildPathInput() {
    final tc = ThemeColors.of(context);
    final field = TextField(
      controller: _pathController,
      focusNode: _pathFocusNode,
      style: TextStyle(
          fontFamily: kMonoFontFamily,
          fontFamilyFallback: kMonoFontFallback,
          fontSize: fMicro,
          color: tc.textMain),
      decoration: InputDecoration(
        isDense: true,
        // 手机：上下留白放大，让输入框本身也够到 kSftpHeaderActSizeMobile 高，
        // 避免「按钮 36、输入框 22」的混搭；桌面保持原值。
        contentPadding: _isMobile
            ? const EdgeInsets.symmetric(horizontal: 8, vertical: 10)
            : const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(rInput), gapPadding: 0),
        focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(rInput),
            borderSide: BorderSide(color: tc.brand, width: 1.5)),
        enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(rInput),
            borderSide: BorderSide(color: tc.border)),
      ),
      onSubmitted: (_) => _submitPath(),
      // 桌面点击输入框外部也退出编辑（手误点偏时不必再找返回箭头）。
      onTapOutside: _isMobile
          ? null
          : (_) {
              _pathFocusNode.unfocus();
              _cancelPathEditing();
            },
    );
    if (!_isMobile) return field;
    return SizedBox(height: kSftpHeaderActSizeMobile, child: field);
  }

  Widget _buildBreadcrumbPath() {
    // 路径格式：/home/user/docs → 面包屑: /home/user/docs（每段可点击）
    final tc = ThemeColors.of(context);
    final parts =
        _controller.currentPath.split('/').where((s) => s.isNotEmpty).toList();
    final widgets = <Widget>[];

    if (parts.isEmpty) {
      // 当前就在根目录
      widgets.add(_pathSegment('/', () => _controller.navigateTo('/')));
    } else {
      // 根斜杠（可点击回到 /）
      widgets.add(_pathSegment('/', () => _controller.navigateTo('/')));
      // 子路径段，每段前面紧跟斜杠
      for (int i = 0; i < parts.length; i++) {
        final accumulated = '/${parts.sublist(0, i + 1).join('/')}';
        final targetPath = accumulated;
        widgets.add(
            _pathSegment(parts[i], () => _controller.navigateTo(targetPath)));
        // 非最后一段后面加斜杠分隔
        if (i < parts.length - 1) {
          widgets.add(Text('/',
              style: TextStyle(
                  fontSize: fMicro,
                  color: tc.textMuted,
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  height: 1.2)));
        }
      }
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: widgets,
      ),
    );
  }

  Widget _pathSegment(String name, VoidCallback onTap) {
    final tc = ThemeColors.of(context);
    final text = Text(
      name,
      style: TextStyle(
        fontFamily: kMonoFontFamily, fontFamilyFallback: kMonoFontFallback,
        fontSize: fMicro,
        // 设计稿 .sftp-crumb：常态灰、悬停才品牌色（hover 由父级
        // InkWell 的 textColor 状态属性驱动）
        color: tc.textSub,
        height: 1.2,
      ),
    );
    // 手机：面包屑每一段也是一个可点目标（回上层目录），撑到头部按钮同档
    // 高度，避免 13px 文字高度当命中区；桌面保持原样（WP5b）。
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(rSmall),
      child: _isMobile
          ? ConstrainedBox(
              constraints:
                  const BoxConstraints(minHeight: kSftpHeaderActSizeMobile),
              child: Center(widthFactor: 1, child: text),
            )
          : text,
    );
  }

  Widget _buildBody() {
    final tc = ThemeColors.of(context);
    if (_controller.isConnecting) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2, color: tc.brand),
            ),
            const SizedBox(height: 8),
            Text(UiText.t('正在连接...', 'Connecting...'),
                style: TextStyle(color: tc.textSub, fontSize: fSmall)),
          ],
        ),
      );
    }

    if (_controller.error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.error_outline, size: 28, color: tc.error),
              const SizedBox(height: 8),
              Text(_controller.error!,
                  style: TextStyle(color: tc.error, fontSize: fMicro),
                  textAlign: TextAlign.center),
              const SizedBox(height: 12),
              ElevatedButton(
                onPressed: _connect,
                style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 4)),
                child: Text(UiText.t('重试', 'Retry'),
                    style: const TextStyle(fontSize: fSmall)),
              ),
            ],
          ),
        ),
      );
    }

    if (_controller.isLoading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (_controller.entries.isEmpty) {
      // 设计稿 .sftp-empty：居中、muted、11px、16 padding
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.folder_open, size: 32, color: tc.textMuted),
              const SizedBox(height: 6),
              Text(UiText.t('空目录', 'Empty folder'),
                  style: TextStyle(color: tc.textMuted, fontSize: fMicro)),
            ],
          ),
        ),
      );
    }

    // 按列表可用宽度决定时间列用完整串还是紧凑串（阈值推导见
    // kSftpFullTimeMinPanelWidth）。LayoutBuilder 放在有子项的列表外层，
    // 空态/错误态不参与。
    return LayoutBuilder(
      builder: (context, constraints) {
        final fullTime = sftpUseFullTimeForWidth(constraints.maxWidth);
        return ListView.builder(
          padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 6),
          itemCount: _controller.entries.length,
          itemBuilder: (context, index) {
            final entry = _controller.entries[index];
            return Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: _buildFileItem(entry, index, fullTime: fullTime),
            );
          },
        );
      },
    );
  }

  Widget _buildFileItem(SftpEntry entry, int index, {required bool fullTime}) {
    final tc = ThemeColors.of(context);
    final isHovered = _hoveredFileIndex == index;
    return SftpFileRow(
      entry: entry,
      tc: tc,
      fullTime: fullTime,
      mobile: _isMobile,
      hovered: isHovered,
      onHover: (inside) {
        if (inside) {
          setState(() => _hoveredFileIndex = index);
        } else if (_hoveredFileIndex == index) {
          setState(() => _hoveredFileIndex = -1);
        }
      },
      onTap: () {
        if (entry.isDirectory) {
          _controller.navigateTo(entry.path);
        } else {
          _showEntryActions(entry);
        }
      },
      onLongPress: () => _showEntryActions(entry),
    );
  }

  /// 计数页脚（设计稿 .sftp-foot：已连接 <host> · <path> · N 项）
  Widget _buildFoot(ThemeColors tc) {
    final n = _controller.entries.length;
    final host = _controller.hostName;
    final label = host == null || host.isEmpty
        ? '${_controller.currentPath} · ${UiText.count(n, '项', 'items')}'
        : '${UiText.t('已连接', 'Connected')} $host'
            ' · ${_controller.currentPath}'
            ' · ${UiText.count(n, '项', 'items')}';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: tc.hairline)),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: fMicro, color: tc.textSub),
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildTransferProgress() {
    final tc = ThemeColors.of(context);
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: tc.runBg,
        border: Border(top: BorderSide(color: tc.runLine)),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(
                strokeWidth: 1.5,
                color: tc.run,
                value: _controller.transferProgress),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${_controller.transferName} ${(_controller.transferProgress * 100).toStringAsFixed(0)}%',
              style: TextStyle(
                  fontSize: fMini, color: tc.run, fontFeatures: kTabularFigures),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
