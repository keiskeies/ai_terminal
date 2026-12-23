import 'package:flutter/material.dart';

import '../models/runbook.dart';

/// 工作流图标的 Material 映射层。
///
/// `Runbook.icon` 在库里仍是自由字符串，不迁移老数据：
/// - 老数据 / 内置模板 / 导入 JSON 存的是 emoji 字形（如 `🩺`、`🛡️`）；
/// - 选择器新建或改动时写入 `material:<name>`（稳定名字，换图标库也不用动库）。
///
/// 所有渲染点统一经 [materialIconForRunbookIcon] / [RunbookIcon] 转换，不在调用点
/// 判断格式 —— 否则每一处都要抄一遍兼容逻辑，迟早漏一处。本文件是映射的唯一事实源。

/// 未知图标、旧默认「📋」以及空串统一落到这个图标。
const IconData kRunbookFallbackIcon = Icons.assignment_outlined;

/// `material:<name>` 前缀（新格式）。
const String _kMaterialPrefix = 'material:';

/// 默认图标的名字：新建工作流 / 空串等价于它（对应旧默认 emoji 📋）。
const String kRunbookDefaultIconName = 'assignment';

/// 默认图标的落库值，新建工作流时的初始 `_icon`。
const String kRunbookDefaultIconValue = 'material:$kRunbookDefaultIconName';

/// 图标选择器的一项：稳定名字（落库用 `material:<name>`）、Material 图标，
/// 以及它对应的旧 emoji（用于老数据高亮：老库里的 emoji 仍能选中对应格子）。
class RunbookIconOption {
  /// 稳定名字，只允许 [runbookIconOptions] 里的项，避免任意字符串变成图标。
  final String name;
  final IconData icon;

  /// 对应的旧 emoji（不带变体选择符 U+FE0F）。
  final String emoji;

  const RunbookIconOption({
    required this.name,
    required this.icon,
    required this.emoji,
  });

  /// 写入 `Runbook.icon` 的值。
  String get value => '$_kMaterialPrefix$name';
}

/// 选择器可选的 15 个图标（顺序沿用原 `_kEmojiIcons` 的 15 个 emoji）。
///
/// 名字必须唯一；图标可以重复（目前没有重复，但去重只按 [RunbookIconOption.name]）。
const List<RunbookIconOption> runbookIconOptions = [
  RunbookIconOption(
      name: 'monitor_heart', icon: Icons.monitor_heart_outlined, emoji: '🩺'),
  RunbookIconOption(name: 'shield', icon: Icons.shield_outlined, emoji: '🛡'),
  RunbookIconOption(name: 'save', icon: Icons.save_outlined, emoji: '💾'),
  RunbookIconOption(name: 'language', icon: Icons.language, emoji: '🌐'),
  RunbookIconOption(
      name: 'settings', icon: Icons.settings_outlined, emoji: '⚙'),
  RunbookIconOption(name: 'lock', icon: Icons.lock_outline, emoji: '🔐'),
  RunbookIconOption(
      name: 'rocket', icon: Icons.rocket_launch_outlined, emoji: '🚀'),
  RunbookIconOption(
      name: 'inventory', icon: Icons.inventory_2_outlined, emoji: '📦'),
  RunbookIconOption(name: 'build', icon: Icons.build_outlined, emoji: '🔧'),
  RunbookIconOption(
      name: 'assignment', icon: Icons.assignment_outlined, emoji: '📋'),
  RunbookIconOption(
      name: 'fire', icon: Icons.local_fire_department_outlined, emoji: '🔥'),
  RunbookIconOption(
      name: 'warning', icon: Icons.warning_amber_outlined, emoji: '⚠'),
  RunbookIconOption(
      name: 'check', icon: Icons.check_circle_outline, emoji: '✅'),
  RunbookIconOption(name: 'search', icon: Icons.search, emoji: '🔍'),
  RunbookIconOption(
      name: 'trending_up', icon: Icons.trending_up, emoji: '📈'),
];

/// 已知 emoji → Material 图标。键是去掉变体选择符 U+FE0F 后的基础字符：
/// 内置模板与老库里的 `🛡️`、`⚙️`、`⚠️`、`🗄️`、`🕵️` 都带 U+FE0F，匹配前统一剥掉。
///
/// 前 15 项直接从 [runbookIconOptions] 派生（不手抄第二份，避免选择器与映射漂移）；
/// 后 5 项是内置模板独有的旧 emoji，只用于显示，不在选择器里可选。
final Map<String, IconData> kRunbookEmojiIconMap = {
  // —— 15 个可选图标 ——
  for (final o in runbookIconOptions) o.emoji: o.icon,
  // —— 仅内置模板使用的 5 个 ——
  '🚨': Icons.emergency_outlined,
  '🧠': Icons.psychology_outlined,
  '🐢': Icons.slow_motion_video,
  '🗄': Icons.storage_outlined,
  '🕵': Icons.policy_outlined,
};

/// 按 `material:<name>` 的 name 反查选项（白名单）。
final Map<String, RunbookIconOption> _runbookIconOptionByName = {
  for (final o in runbookIconOptions) o.name: o,
};

/// 去掉变体选择符 U+FE0F：`🛡️`（U+1F6E1 U+FE0F）与 `🛡` 视为同一个 emoji。
String _stripVariationSelector(String s) => s.replaceAll('\uFE0F', '');

/// 把 `Runbook.icon` 的存储值解析成 Material 图标。
///
/// - `material:<name>` → 白名单内查表；未知 name 回退 [kRunbookFallbackIcon]；
/// - 已知 emoji（含带 U+FE0F 的变体）→ 对应 Material 图标；
/// - 空串 → 按旧默认「📋」（[kRunbookFallbackIcon]）；
/// - 其它未知 emoji / 字符串 → 回退 [kRunbookFallbackIcon]（信息损失可接受，
///   原值仍保留在库里与编辑页）。
IconData materialIconForRunbookIcon(String raw) {
  final v = raw.trim();
  if (v.isEmpty) return kRunbookFallbackIcon;
  if (v.startsWith(_kMaterialPrefix)) {
    final option = _runbookIconOptionByName[v.substring(_kMaterialPrefix.length)];
    return option?.icon ?? kRunbookFallbackIcon;
  }
  return kRunbookEmojiIconMap[_stripVariationSelector(v)] ??
      kRunbookFallbackIcon;
}

/// 解析出选择器里对应的那一项（用于高亮当前选中格）。
///
/// 新值 `material:<name>` 按名字匹配；老值 emoji 经去变体选择符后按 emoji 匹配；
/// 空串当默认项；内置独有的旧 emoji（如 🚨）不在可选列表里 → 返回 null（不选中任何格）。
RunbookIconOption? runbookIconOptionFor(String raw) {
  final v = raw.trim();
  if (v.isEmpty) return _runbookIconOptionByName[kRunbookDefaultIconName];
  if (v.startsWith(_kMaterialPrefix)) {
    return _runbookIconOptionByName[v.substring(_kMaterialPrefix.length)];
  }
  final emoji = _stripVariationSelector(v);
  for (final o in runbookIconOptions) {
    if (o.emoji == emoji) return o;
  }
  return null;
}

IconData _iconByName(String name) =>
    _runbookIconOptionByName[name]?.icon ?? kRunbookFallbackIcon;

/// 分类默认图标（分区标题与分类下拉共用）。取值是 [runbookIconOptions] 的 name，
/// 与选择器同源；等价于原来的 `_kCategoryEmoji` 6 个 emoji 的映射结果。
IconData runbookCategoryIcon(RunbookCategory category) {
  switch (category) {
    case RunbookCategory.inspection:
      return _iconByName('monitor_heart');
    case RunbookCategory.security:
      return _iconByName('shield');
    case RunbookCategory.deployment:
      return _iconByName('rocket');
    case RunbookCategory.troubleshooting:
      return _iconByName('build');
    case RunbookCategory.maintenance:
      return _iconByName('settings');
    case RunbookCategory.custom:
      return _iconByName('assignment');
  }
}

/// 渲染：把 `Runbook.icon`（旧 emoji 或 `material:<name>`）画成
/// 单色 Material 图标，颜色随 [color] 传入的主题 token 走（深浅色自适应）。
class RunbookIcon extends StatelessWidget {
  /// `Runbook.icon` 原始值，或选择器写出的 `material:<name>`。
  final String icon;

  /// 图标边长。调用点沿用被替换的 emoji 字号档位并写明依据。
  final double size;

  final Color? color;

  const RunbookIcon({
    super.key,
    required this.icon,
    required this.size,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Icon(materialIconForRunbookIcon(icon), size: size, color: color);
  }
}
