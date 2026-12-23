// WP8：工作流图标 emoji → Material 图标的映射契约。
//
// Runbook.icon 在库里仍是自由字符串（老数据/内置模板是 emoji，选择器新写入
// `material:<name>`），所有渲染点统一走 runbook_icon.dart 的映射层。这组测试
// 钉住三件事：
// 1. 15 个可选 emoji + 12 个内置模板 icon 每一个都有明确映射，不会悄悄落到回退图标；
// 2. `material:<name>` 只认白名单内的 name，未知串一律回退，不会把任意字符串变成图标；
// 3. 带变体选择符 U+FE0F 的 emoji 与不带的基础字符映射一致（老库与内置模板带 U+FE0F）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/builtin_runbooks.dart';
import 'package:ai_terminal/models/runbook.dart';
import 'package:ai_terminal/widgets/runbook_icon.dart';

/// 12 个内置模板逐一写死期望图标：不引用映射表本身，防止「表被改坏、测试跟着表走」。
const Map<String, IconData> _kExpectedBuiltinIcons = {
  'builtin_health_check': Icons.monitor_heart_outlined, // 🩺
  'builtin_stack_inspection': Icons.inventory_2_outlined, // 📦
  'builtin_service_down': Icons.emergency_outlined, // 🚨
  'builtin_cpu_spike': Icons.local_fire_department_outlined, // 🔥
  'builtin_mem_leak': Icons.psychology_outlined, // 🧠
  'builtin_disk_check': Icons.save_outlined, // 💾
  'builtin_slow_query': Icons.slow_motion_video, // 🐢
  'builtin_app_deploy': Icons.rocket_launch_outlined, // 🚀
  'builtin_config_push': Icons.lock_outline, // 🔐
  'builtin_db_backup': Icons.storage_outlined, // 🗄️
  'builtin_security_audit': Icons.shield_outlined, // 🛡️
  'builtin_intrusion_detect': Icons.policy_outlined, // 🕵️
};

void main() {
  group('runbookIconOptions', () {
    test('共 15 项，name 唯一，emoji 不带变体选择符', () {
      expect(runbookIconOptions.length, 15);
      final names = runbookIconOptions.map((o) => o.name).toList();
      expect(names.toSet().length, names.length, reason: 'name 是落库的 material:name，必须唯一');
      for (final o in runbookIconOptions) {
        expect(o.emoji.contains('\uFE0F'), isFalse,
            reason: '键统一去掉 U+FE0F，选项里的 emoji 也应是基础字符');
        expect(o.emoji.isNotEmpty, isTrue);
      }
    });

    test('每项的 emoji 与 material:<name> 都解析回同一 IconData', () {
      for (final o in runbookIconOptions) {
        expect(materialIconForRunbookIcon(o.emoji), o.icon,
            reason: '${o.name} 的 emoji ${o.emoji} 映射不一致');
        expect(materialIconForRunbookIcon('material:${o.name}'), o.icon,
            reason: '${o.name} 的 material: name 反查失败');
        expect(materialIconForRunbookIcon(o.value), o.icon);
      }
    });

    test('默认图标值解析为回退图标（与旧默认 📋 一致）', () {
      expect(kRunbookDefaultIconValue, 'material:assignment');
      expect(materialIconForRunbookIcon(kRunbookDefaultIconValue),
          kRunbookFallbackIcon);
      expect(materialIconForRunbookIcon('📋'), kRunbookFallbackIcon);
    });
  });

  group('内置模板 12 个 icon 全部有映射', () {
    test('每个内置模板映射到预期 Material 图标，且不是回退', () {
      final all = BuiltinRunbooks.all;
      expect(all.length, 12);
      for (final b in all) {
        final expected = _kExpectedBuiltinIcons[b.id];
        expect(expected, isNotNull, reason: '新增内置模板 ${b.id} 时请补期望映射');
        final mapped = materialIconForRunbookIcon(b.icon);
        expect(mapped, expected, reason: '${b.id} (${b.icon}) 映射错');
        // 回退图标是 assignment_outlined（旧默认 📋）；内置模板没有用 📋 的，
        // 所以落到回退就说明漏了映射。
        expect(mapped, isNot(kRunbookFallbackIcon),
            reason: '${b.id} (${b.icon}) 落到了回退图标');
      }
    });

    test('带 U+FE0F 的内置 emoji 也能映射（🛡️🗄️🕵️）', () {
      // 先确认内置值确实带变体选择符（老库数据同理）。
      final values = BuiltinRunbooks.all.map((b) => b.icon).toSet();
      expect(values.any((v) => v.contains('\uFE0F')), isTrue,
          reason: '内置模板应至少有一个带 U+FE0F 的 emoji 用来覆盖该路径');
      expect(materialIconForRunbookIcon('🛡️'), Icons.shield_outlined);
      expect(materialIconForRunbookIcon('🗄️'), Icons.storage_outlined);
      expect(materialIconForRunbookIcon('🕵️'), Icons.policy_outlined);
      expect(materialIconForRunbookIcon('⚠️'), Icons.warning_amber_outlined);
    });

    test('映射表覆盖 15 可选 + 5 内置独有', () {
      expect(kRunbookEmojiIconMap.length, 20);
      for (final o in runbookIconOptions) {
        expect(kRunbookEmojiIconMap[o.emoji], o.icon);
      }
      expect(kRunbookEmojiIconMap['🚨'], Icons.emergency_outlined);
      expect(kRunbookEmojiIconMap['🧠'], Icons.psychology_outlined);
      expect(kRunbookEmojiIconMap['🐢'], Icons.slow_motion_video);
      expect(kRunbookEmojiIconMap['🗄'], Icons.storage_outlined);
      expect(kRunbookEmojiIconMap['🕵'], Icons.policy_outlined);
    });
  });

  group('回退与白名单', () {
    test('material:unknown / 未知 emoji / 空串 / 普通字符串都回退', () {
      expect(materialIconForRunbookIcon('material:unknown'),
          kRunbookFallbackIcon);
      expect(materialIconForRunbookIcon('🚁'), kRunbookFallbackIcon);
      expect(materialIconForRunbookIcon(''), kRunbookFallbackIcon);
      expect(materialIconForRunbookIcon('  '), kRunbookFallbackIcon);
      expect(materialIconForRunbookIcon('not-an-icon'),
          kRunbookFallbackIcon);
      // 不带白名单前缀的裸 name 不算新格式。
      expect(materialIconForRunbookIcon('monitor_heart'),
          kRunbookFallbackIcon);
    });

    test('material: 前缀大小写/空白不宽松匹配，避免把任意字符串变图标', () {
      expect(materialIconForRunbookIcon('material: MONITOR_HEART'),
          kRunbookFallbackIcon);
      expect(materialIconForRunbookIcon('material:monitor_heart '),
          Icons.monitor_heart_outlined,
          reason: 'trim 后匹配是合理的（导入 JSON 可能带尾随空格）');
    });
  });

  group('runbookIconOptionFor（选中态反查）', () {
    test('material:<name> 与老 emoji（含 U+FE0F）都能反查到同一项', () {
      expect(runbookIconOptionFor('material:shield')?.name, 'shield');
      expect(runbookIconOptionFor('🛡️')?.name, 'shield');
      expect(runbookIconOptionFor('🛡')?.name, 'shield');
      expect(runbookIconOptionFor('🔍')?.name, 'search');
    });

    test('空串当默认项；内置独有 emoji 与未知串不选中任何格', () {
      expect(runbookIconOptionFor('')?.name, 'assignment');
      expect(runbookIconOptionFor('material:assignment')?.name, 'assignment');
      expect(runbookIconOptionFor('🚨'), isNull,
          reason: '🚨 不在 15 个可选图标里');
      expect(runbookIconOptionFor('material:nope'), isNull);
      expect(runbookIconOptionFor('🚁'), isNull);
    });
  });

  group('分类图标', () {
    test('6 个分类都有图标，且与选择器 15 项同源', () {
      final optionIcons = runbookIconOptions.map((o) => o.icon).toSet();
      final categoryIcons =
          RunbookCategory.values.map(runbookCategoryIcon).toList();
      expect(categoryIcons.length, 6);
      for (final c in categoryIcons) {
        expect(optionIcons.contains(c), isTrue,
            reason: '分类图标应来自可选的 15 个图标，避免出现选择器里选不到的图标');
      }
      // 顺带验证切换表完整（每个枚举值都有分支，不会抛）。
      expect(runbookCategoryIcon(RunbookCategory.custom),
          Icons.assignment_outlined);
    });
  });

  group('RunbookIcon widget', () {
    testWidgets('渲染 Icon，icon 数据 / 尺寸 / 颜色都正确', (tester) async {
      const color = Color(0xFF11AA88);
      await tester.pumpWidget(const MaterialApp(
        home: Center(
          child: RunbookIcon(icon: '🩺', size: 20, color: color),
        ),
      ));

      final icon = tester.widget<Icon>(find.byType(Icon));
      expect(icon.icon, Icons.monitor_heart_outlined);
      expect(icon.size, 20);
      expect(icon.color, color);
    });

    testWidgets('material: 值与未知值分别渲染对应图标与回退图标', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Column(
          children: [
            RunbookIcon(icon: 'material:rocket', size: 14),
            RunbookIcon(icon: '🚁', size: 18),
          ],
        ),
      ));

      final icons = tester.widgetList<Icon>(find.byType(Icon)).toList();
      expect(icons, hasLength(2));
      expect(icons[0].icon, Icons.rocket_launch_outlined);
      expect(icons[0].size, 14);
      expect(icons[1].icon, kRunbookFallbackIcon);
      expect(icons[1].size, 18);
    });
  });
}
