import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/constants.dart';
import 'package:ai_terminal/core/theme.dart';

/// 暗色主题的 inputDecorationTheme 契约（回归）：
/// 曾整套照搬浅色 token（fillColor cBgLight #EDF0EE、cBrandLight 描边…），
/// 暗色下所有没显式写 fillColor 的 TextField（SFTP 文件编辑器最明显）
/// 变成白底「白纸黄字」，根本读不出来。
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
  group('暗色 inputDecorationTheme', () {
    final t = AppTheme.darkTheme.inputDecorationTheme;

    test('填充是深色 canvas（cBg），不是浅色 cBgLight', () {
      expect(t.fillColor, cBg);
      expect(_luminance(t.fillColor!), lessThan(0.05),
          reason: '暗色输入框填充必须足够暗，实际亮度 ${_luminance(t.fillColor!)}');
    });

    test('描边/焦点/错误色都用深色 token', () {
      Color? side(InputBorder? b) => b is OutlineInputBorder ? b.borderSide.color : null;
      expect(side(t.enabledBorder), cBorder);
      expect(side(t.border), cBorder);
      expect(side(t.focusedBorder), cBrand);
      expect(side(t.errorBorder), cStatusError);
      expect(side(t.focusedErrorBorder), cStatusError);
    });

    test('提示文字在填充上 ≥ 4.5:1；焦点蓝在填充上 ≥ 4.5:1', () {
      expect(_contrast(t.hintStyle!.color!, t.fillColor!),
          greaterThanOrEqualTo(4.5));
      expect(_contrast(cBrand, t.fillColor!), greaterThanOrEqualTo(4.5));
    });
  });

  group('浅色 inputDecorationTheme 不被暗色修复带偏', () {
    final t = AppTheme.lightTheme.inputDecorationTheme;

    test('仍是浅色填充与浅色描边 token', () {
      expect(t.fillColor, cSurfaceLight);
      expect(_luminance(t.fillColor!), greaterThan(0.5));
      final b = t.enabledBorder;
      expect(b is OutlineInputBorder ? b.borderSide.color : null,
          cBorderLightTheme);
    });
  });
}
