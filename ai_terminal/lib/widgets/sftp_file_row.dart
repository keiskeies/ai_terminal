import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../services/sftp_service.dart';

/// SFTP 文件行（纯展示叶子）：只负责把一条 [SftpEntry] 画成一行，
/// 不持有任何状态机/控制器引用。
///
/// 从 `sftp_panel.dart` 的 `_buildFileItem` 抽出，一是让 320 宽面板下
/// 「时间/大小不被省略号截断」能被 widget 测试直接验证（SftpPanel 内部
/// 自建 SftpController，没有注入点），二是让列宽/行高的推导有唯一出处。
class SftpFileRow extends StatelessWidget {
  final SftpEntry entry;
  final ThemeColors tc;

  /// 是否使用完整的 16 字符时间串（`YYYY-MM-DD HH:MM`，列宽 [kSftpTimeColWidthFull]）。
  /// false 时使用紧凑串 [SftpEntry.displayModifiedTimeCompact]（列宽 [kSftpTimeColWidthCompact]）。
  /// 由面板按 LayoutBuilder 的约束宽（内容宽）与 [kSftpFullTimeMinPanelWidth]
  /// 比较后传入（面板嵌入时内容宽 = 面板宽 − 1px 左边框）。
  final bool fullTime;

  /// 手机布局（行高下限 [kSftpRowMinHeightMobile]）还是桌面（[kSftpRowMinHeightDesktop]）。
  final bool mobile;

  /// 当前行是否处于 hover 高亮。
  final bool hovered;

  /// hover 进入/离开：true = 进入本行，false = 离开本行。
  final ValueChanged<bool>? onHover;

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const SftpFileRow({
    super.key,
    required this.entry,
    required this.tc,
    required this.fullTime,
    this.mobile = false,
    this.hovered = false,
    this.onHover,
    this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    // 右侧信息: 大小、修改时间（无权限列）
    final sizeStr = entry.isDirectory ? '--' : entry.displaySize;
    final fullTimeStr = entry.displayModifiedTime;
    final timeStr = fullTime ? fullTimeStr : entry.displayModifiedTimeCompact;

    // v4：大小/时间列 = mono 11 tabular t3（textSub）；等宽 + 等宽数字保证
    // 不同行的小数点/冒号逐列对齐。族名必须保持字面量 'JetBrainsMono'：
    // test/sftp_row_layout_test.dart 按该族名量进给宽度校准列宽（kSftpSizeColWidth 等）。
    final valueStyle = TextStyle(
      fontSize: fMicro,
      color: tc.textSub,
      fontFamily: 'JetBrainsMono',
      fontFamilyFallback: kMonoFontFallback,
      fontFeatures: kTabularFigures,
    );

    return MouseRegion(
      onEnter: (_) => onHover?.call(true),
      onExit: (_) => onHover?.call(false),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(rSmall),
        child: Container(
          constraints: BoxConstraints(
            minHeight:
                mobile ? kSftpRowMinHeightMobile : kSftpRowMinHeightDesktop,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          // 设计稿 .sftp-row：行本身是圆角块，hover 上控件底色；
          // 不再用 0.3px 分隔线切行。
          decoration: BoxDecoration(
            color: hovered ? tc.surface : null,
            borderRadius: BorderRadius.circular(rSmall),
          ),
          child: Row(
            children: [
              Icon(sftpFileIcon(entry),
                  size: 15, color: sftpFileIconColor(entry, tc)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  entry.name,
                  style: TextStyle(
                    fontSize: fMicro,
                    color: tc.textBody,
                    fontWeight:
                        entry.isDirectory ? FontWeight.w500 : FontWeight.normal,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 4),
              // 大小列：列宽推导见 kSftpSizeColWidth；tooltip 给完整文本兜底
              Tooltip(
                message: sizeStr,
                child: SizedBox(
                  width: kSftpSizeColWidth,
                  child: Text(
                    sizeStr,
                    style: valueStyle,
                    textAlign: TextAlign.right,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // 修改时间列：tooltip 恒为完整 `YYYY-MM-DD HH:MM`，任何宽度下可看全
              Tooltip(
                message: fullTimeStr,
                child: SizedBox(
                  width: fullTime
                      ? kSftpTimeColWidthFull
                      : kSftpTimeColWidthCompact,
                  child: Text(
                    timeStr,
                    style: valueStyle,
                    textAlign: TextAlign.right,
                    overflow: TextOverflow.ellipsis,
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

// ===== 列宽 / 行高常量（推导依据：JetBrainsMono 进给宽度 = 0.6em）=====
//
// 度量来源：assets/fonts/JetBrainsMono-Regular.ttf 的 hmtx 首项 advance = 600、
// head.unitsPerEm = 1000 → 每字符 0.6em。fMicro = 11px 时每字符 6.6px。
// 以下宽度都 = 字符数 × 6.6 + 余量（吸收子像素取整与字体回退的细微差异）。

/// 大小列宽：最宽的合法值是 `1023.9 MB` 这类 9 字符（`1023.9` + 空格 + 2 位单位）
/// → 9 × 6.6 = 59.4px；8 字符的 `1023.9 KB` 是 52.8px。给 ~4.6px 余量取整到 64
/// （旧值 58 对 9 字符直接放不下，对 8 字符也只剩 5.2px）。
const double kSftpSizeColWidth = 64;

/// 完整时间列宽：`YYYY-MM-DD HH:MM` 固定 16 字符 → 16 × 6.6 = 105.6px，
/// 取整并留 6.4px 余量 → 112（设计稿 WP6 的 112 即由此来）。
const double kSftpTimeColWidthFull = 112;

/// 紧凑时间列宽：`MM-DD HH:MM` 11 字符 → 11 × 6.6 = 72.6px（跨年 `YYYY-MM-DD`
/// 10 字符 = 66px），留 ~11px 余量 → 84（旧列宽 76 仍放不下 11 字符，故不能用 76）。
const double kSftpTimeColWidthCompact = 84;

/// 列表内容宽（LayoutBuilder 约束宽 = 面板宽 − 1px 左边框）达到该值时改用完整
/// 时间串（列宽 112），否则用紧凑串（列宽 84）。
///
/// 推导（默认 320 宽面板，嵌入模式，ListView 左右 padding 各 6、行内左右各 6）：
/// - 非名称固定占用（紧凑）= 列表 12 + 行内 12 + 图标 15 + 图标后 6 + 大小前 4
///   + 大小列 64 + 时间前 6 + 时间列 84 = 203 → 内容宽 319 时名称列剩 116px
///   ≈ 10.5 个中文字符（11px 方块字）或 ~19 个 ASCII，满足「≥10 个汉字」。
/// - 非名称固定占用（完整）= 203 - 84 + 112 = 231 → 内容宽 380 时名称列剩 149px
///   ≈ 13.5 个中文字符。低于 380 就切完整串会把名称压到不足 10 个汉字。
/// 桌面右侧 SFTP 面板默认 320、可拖到 600：≥380 后显示完整 16 字符串。
const double kSftpFullTimeMinPanelWidth = 380;

/// 桌面行高下限（设计稿 .sftp-row 密度 30）。
const double kSftpRowMinHeightDesktop = 30;

/// 手机行高下限：40（触控行目标；Material 建议 48、iOS HIG 44，业内下限 36–40，
/// 按设计稿 WP6 取 40，桌面密度不放大）。
const double kSftpRowMinHeightMobile = 40;

/// 列表内容宽（LayoutBuilder 约束宽）→ 是否用完整时间串
/// （供面板的 LayoutBuilder 与测试共用同一判定）。
bool sftpUseFullTimeForWidth(double contentWidth) =>
    contentWidth >= kSftpFullTimeMinPanelWidth;

/// 文件类型图标（按扩展名，纯展示）。
IconData sftpFileIcon(SftpEntry entry) {
  if (entry.isDirectory) return Icons.folder;
  final ext = p.extension(entry.name).toLowerCase();
  switch (ext) {
    case '.txt':
    case '.md':
    case '.log':
      return Icons.description;
    case '.py':
    case '.js':
    case '.ts':
    case '.dart':
    case '.java':
    case '.go':
    case '.rs':
    case '.c':
    case '.cpp':
    case '.h':
    case '.sh':
    case '.bash':
    case '.zsh':
      return Icons.code;
    case '.json':
    case '.yaml':
    case '.yml':
    case '.xml':
    case '.toml':
    case '.ini':
    case '.conf':
    case '.cfg':
      return Icons.settings;
    case '.jpg':
    case '.jpeg':
    case '.png':
    case '.gif':
    case '.svg':
    case '.webp':
      return Icons.image;
    case '.zip':
    case '.tar':
    case '.gz':
    case '.bz2':
    case '.xz':
    case '.7z':
    case '.rar':
      return Icons.archive;
    default:
      return Icons.insert_drive_file;
  }
}

/// 文件类型图标颜色：设计稿 .sftp-ic —— 目录统一金色，文件统一品牌色
/// （不再按扩展名分色）。
Color sftpFileIconColor(SftpEntry entry, ThemeColors tc) =>
    entry.isDirectory ? tc.gold : tc.brand;
