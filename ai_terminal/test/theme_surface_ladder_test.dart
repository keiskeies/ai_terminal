import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/constants.dart';

/// sRGB 相对亮度（WCAG 定义）
double _lin(double v) =>
    v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color c) =>
    0.2126 * _lin(c.r) + 0.7152 * _lin(c.g) + 0.0722 * _lin(c.b);

double _contrast(Color a, Color b) {
  final hi = _luminance(a);
  final lo = _luminance(b);
  return (math.max(hi, lo) + 0.05) / (math.min(hi, lo) + 0.05);
}

void main() {
  group('暗色表面阶梯', () {
    test('6 档表面严格递增：inset < canvas < s1 < s2 < s3 < s4', () {
      // v4 工业仪表 6 档阶梯（docs/ui-instrument-v4-design.md §2.1）：
      // inset 终端/代码 < canvas 窗口底 < s1 卡片 < s2 悬停/数据卡 < s3 浮层 < s4 选中/控件底。
      final steps = [
        cTerminalBg,
        cBg,
        cCard,
        cCardData,
        cCardElevated,
        cSurface,
      ];
      final names = [
        'inset(terminalBg)',
        'canvas(bg)',
        's1(card)',
        's2(cardData)',
        's3(cardElevated)',
        's4(surface)',
      ];
      for (var i = 1; i < steps.length; i++) {
        expect(_luminance(steps[i]) > _luminance(steps[i - 1]), isTrue,
            reason: '${names[i]} 没有比 ${names[i - 1]} 更亮');
      }
    });

    test('相邻档差足够肉眼分辨（前四步 ≥ 0.0017 L，最高两档 ≥ 0.0034 / 0.008）', () {
      // 低亮度区每档 ≥ 0.0017 L ≈ 4 个 8-bit 台阶；s3−s2 实测 .00345、s4−s3 实测 .00911
      // 专为"选中行/控件底"（docs/ui-instrument-v4-design.md §2.1）。
      expect(_luminance(cBg) - _luminance(cTerminalBg),
          greaterThanOrEqualTo(0.0017));
      expect(_luminance(cCard) - _luminance(cBg),
          greaterThanOrEqualTo(0.0017));
      expect(_luminance(cCardData) - _luminance(cCard),
          greaterThanOrEqualTo(0.0017));
      expect(_luminance(cCardElevated) - _luminance(cCardData),
          greaterThanOrEqualTo(0.0034));
      expect(_luminance(cSurface) - _luminance(cCardElevated),
          greaterThanOrEqualTo(0.008));
    });

    test('终端输出沿用 inset（不再夹在两档之间）', () {
      expect(cTerminalOutput, cTerminalBg);
    });

    test('深色语义色在全部表面上 ≥4.5:1（run/ok/warn/error）', () {
      final surfaces = {
        'bg': cBg,
        'card': cCard,
        'cardElevated': cCardElevated,
        'surface': cSurface,
        'dataCard': cCardData,
      };
      final inks = {
        'run': cBrand,
        'ok': cStatusOk,
        'warn': cStatusWarn,
        'error': cStatusError,
      };
      for (final ink in inks.entries) {
        for (final s in surfaces.entries) {
          expect(_contrast(ink.value, s.value), greaterThanOrEqualTo(4.5),
              reason: '${ink.key} on ${s.key}');
        }
      }
    });

    test('实心填充上的 onAccent 对比度：深色墨 / 浅色白', () {
      for (final fill in [cBrand, cStatusOk, cStatusWarn, cStatusError]) {
        expect(_contrast(cOnAccentDark, fill), greaterThanOrEqualTo(4.5));
      }
      for (final fill in [
        cBrandLight,
        cStatusOkLight,
        cStatusWarnLight,
        cStatusErrorLight,
      ]) {
        expect(_contrast(cOnAccentLight, fill), greaterThanOrEqualTo(4.5));
      }
    });

    test('深色全表面小字号对比度：三档灰字在最亮控件底上仍 ≥4.5:1', () {
      // 与浅色组同构的收紧契约（WP1）：小字号集中在 11px（过程证据/徽标），
      // cSurface 是抽屉未选中标签、卡片 hover、AgentGoalBanner 的底色。旧值
      // sub/muted 在 cSurface 上只有 4.13 / 3.56，低于 WCAG AA 4.5:1。
      // 契约：正文三档灰字对全部深色表面都不低于 4.5。
      final surfaces = {
        'bg': cBg,
        'card': cCard,
        'cardElevated': cCardElevated,
        'surface': cSurface,
        'dataCard': cCardData,
      };
      final inks = {
        'textBody': cTextBody,
        'textSub': cTextSub,
        'textMuted': cTextMuted,
      };
      for (final ink in inks.entries) {
        for (final s in surfaces.entries) {
          expect(_contrast(ink.value, s.value), greaterThanOrEqualTo(4.5),
              reason: '${ink.key} on ${s.key}');
        }
      }
    });

    test('AI 回答卡片改透明填充后，文字在面板底色上仍够读', () {
      // 设计变更：执行清单 / 结论 / 证据 / 命令 / 事件卡与 demo 一致，不再填
      // 背景色，只靠 1px 边框 + 间距分层，内容直接坐在面板 cCard 上。
      // 原来的"数据卡片必须比气泡亮一档"契约随之作废；这里守住去掉底色之后
      // 最容易退化的一环——11px 小字在面板底色上的对比度。
      expect(_contrast(cTextBody, cCard), greaterThanOrEqualTo(4.5));
      expect(_contrast(cTextSub, cCard), greaterThanOrEqualTo(4.5));
      expect(_contrast(cTextMuted, cCard), greaterThanOrEqualTo(4.5));
    });
  });

  group('浅色表面阶梯', () {
    test('代码层比它的容器暗，不再与面板同为纯白', () {
      expect(_luminance(cTerminalBgLight) < _luminance(cCardLight), isTrue);
      expect(_luminance(cTerminalOutputLight) < _luminance(cTerminalBgLight),
          isTrue);
      expect(_luminance(cCardLight) < _luminance(cCardElevatedLight), isTrue);
      expect(_luminance(cSurfaceLight) < _luminance(cBgLight), isTrue);
      expect(_luminance(cCardLight) - _luminance(cTerminalBgLight),
          greaterThanOrEqualTo(0.03));
    });

    test('正文与次级文字在卡片、控件底上都够 4:1', () {
      expect(_contrast(cTextMainLight, cCardLight), greaterThanOrEqualTo(7.0));
      expect(_contrast(cTextSubLight, cCardLight), greaterThanOrEqualTo(4.5));
      expect(
          _contrast(cTextSubLight, cSurfaceLight), greaterThanOrEqualTo(4.0));
    });

    test('浅色 AI 卡片透明填充后，小字在面板底色上仍够 4.5:1', () {
      // 同深色：卡片不再用 cCardDataLight 做凹陷，内容直接坐在 cCardLight 上
      expect(_contrast(cTextMainLight, cCardLight), greaterThanOrEqualTo(7.0));
      expect(_contrast(cTextBodyLight, cCardLight), greaterThanOrEqualTo(4.5));
      expect(_contrast(cTextSubLight, cCardLight), greaterThanOrEqualTo(4.5));
    });

    test('浅色全表面小字号对比度：灰字与语义色在最暗控件底上仍 ≥4.5:1', () {
      // 小字号（11-12px）是浅色模式的集中翻车点：旧 sub/muted 在控件底
      // (cSurfaceLight) 上只有 4.1 / 2.6。契约：所有文字与语义色对全部
      // 浅色表面（bg/卡片/浮层/控件/终端底）都不低于 4.5。
      final surfaces = {
        'bg': cBgLight,
        'card': cCardLight,
        'cardElevated': cCardElevatedLight,
        'surface': cSurfaceLight,
        'terminalBg': cTerminalBgLight,
        'terminalOutput': cTerminalOutputLight,
        'dataCard': cCardDataLight,
      };
      // 浅色 6 档顺序：inset < s4 < 代码块底 < canvas < s2 < s1 < s3（纯白）。
      expect(_luminance(cTerminalOutputLight) < _luminance(cSurfaceLight), isTrue);
      expect(_luminance(cSurfaceLight) < _luminance(cTerminalBgLight), isTrue);
      expect(_luminance(cTerminalBgLight) < _luminance(cBgLight), isTrue);
      expect(_luminance(cBgLight) < _luminance(cCardDataLight), isTrue);
      expect(_luminance(cCardDataLight) < _luminance(cCardLight), isTrue);
      expect(_luminance(cCardLight) < _luminance(cCardElevatedLight), isTrue);
      final inks = {
        'textSub': cTextSubLight,
        'textMuted': cTextMutedLight,
        'brand': cBrandLight,
        'ok': cStatusOkLight,
        'warn': cStatusWarnLight,
        'error': cStatusErrorLight,
        'gold': cGoldLight,
      };
      for (final ink in inks.entries) {
        for (final s in surfaces.entries) {
          expect(_contrast(ink.value, s.value), greaterThanOrEqualTo(4.5),
              reason: '${ink.key} on ${s.key}');
        }
      }
    });
  });
}
