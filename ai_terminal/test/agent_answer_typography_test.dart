// WP1：AI 回答正文可读性契约。
//
// 旧值 fAgentBody = 10.0 是全局最小字号档，比过程证据（fMicro 11）还小，
// 同一条回答里正文比它自己引用的行内代码（fMono 13）还小；且正文 w500 在
// 13px 中文下发糊、与 h3/加粗的 w600/w700 拉不开字重差。
//
// 样式表由 terminal_page.dart 的顶层纯函数 buildAgentMarkdownStyle 提供，
// 历史消息与流式增量两条路径都走它；这里用同一个函数渲染真实 MarkdownBody，
// 从 RichText 的 TextSpan 里读回字号 / 字重，验证的是 flutter_markdown 合并
// 之后的实际结果（含 `strong` 叠加在 w400 正文上的默认加粗）。
import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/constants.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/core/theme_colors.dart';
import 'package:ai_terminal/pages/terminal_page.dart';

/// 在 RichText 的 span 树里找文本恰为 [text] 的叶子，返回它生效的样式。
/// flutter_markdown 给每个文本节点都写全了继承后的 TextStyle，直接读即可。
TextStyle? _spanStyleFor(WidgetTester tester, String text) {
  for (final richText in tester.widgetList<RichText>(find.byType(RichText))) {
    TextStyle? found;
    richText.text.visitChildren((span) {
      if (span is TextSpan && span.text == text) {
        found = span.style;
        return false;
      }
      return true;
    });
    if (found != null) return found;
  }
  return null;
}

void main() {
  group('AI 正文 token 不变量', () {
    test('正文与 fBody 同档，且不低于 fSmall', () {
      expect(fAgentBody, greaterThanOrEqualTo(fSmall),
          reason: 'AI 正文不能低于 12px 小字档');
      expect(fAgentBody, fBody, reason: '正文与 fBody 同档（13px）');
      expect(fAgentBody, greaterThanOrEqualTo(13.0));
      expect(fAgentBody, greaterThan(fMicro),
          reason: '正文不能比过程证据（11px）还小');
      expect(fAgentBody, greaterThanOrEqualTo(fMono),
          reason: '正文不能比同一条回答里的行内代码（fMono 13）小');
    });
  });

  group('buildAgentMarkdownStyle', () {
    testWidgets('正文 13px / w400，标题与代码层级不倒置', (tester) async {
      late ThemeColors tc;
      late MarkdownStyleSheet sheet;
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        home: Builder(builder: (context) {
          tc = ThemeColors.of(context);
          sheet = buildAgentMarkdownStyle(tc);
          return const SizedBox.shrink();
        }),
      ));

      expect(sheet.p!.fontSize, fAgentBody);
      expect(sheet.p!.fontSize, 13.0);
      expect(sheet.p!.fontWeight, FontWeight.w400);
      expect(sheet.p!.height, 1.5);
      expect(sheet.p!.color, tc.textMain);

      // 层级：h2(14) > 正文(13) == 行内代码(13) == h3(13)，h3/标题字重更重
      expect(sheet.h2!.fontSize, greaterThan(sheet.p!.fontSize!));
      expect(sheet.h3!.fontSize, sheet.p!.fontSize);
      expect(sheet.code!.fontSize, fMono);
      expect(sheet.code!.fontSize, lessThanOrEqualTo(sheet.p!.fontSize!));
      expect(sheet.h3!.fontWeight!.value, greaterThan(sheet.p!.fontWeight!.value));
      expect(sheet.h2!.fontWeight!.value, greaterThan(sheet.p!.fontWeight!.value));
      expect(sheet.h1!.fontWeight!.value, greaterThan(sheet.p!.fontWeight!.value));

      // 列表符号跟随正文字号
      expect(sheet.listBullet!.fontSize, fAgentBody);
    });

    testWidgets('MarkdownBody 实际渲染：段落 w400，加粗仍可见，列表同字号',
        (tester) async {
      late ThemeColors tc;
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: Builder(builder: (context) {
            tc = ThemeColors.of(context);
            return MarkdownBody(
              data: '这是一段普通正文。\n\n- 列表项文字\n\n'
                  '带一段**加粗文字**的段落。',
              selectable: false,
              styleSheet: buildAgentMarkdownStyle(tc),
              onTapLink: (text, href, title) {},
            );
          }),
        ),
      ));
      await tester.pump();

      final pStyle = _spanStyleFor(tester, '这是一段普通正文。');
      expect(pStyle, isNotNull, reason: '段落应作为独立 TextSpan 渲染');
      final p = pStyle!;
      expect(p.fontSize, fAgentBody);
      expect(p.fontWeight, FontWeight.w400);
      expect(p.height, 1.5);

      final bulletStyle = _spanStyleFor(tester, '列表项文字');
      expect(bulletStyle, isNotNull, reason: '列表项正文应可读出');
      final bullet = bulletStyle!;
      expect(bullet.fontSize, fAgentBody,
          reason: '列表项正文与段落同字号，不能掉回小字号档');
      expect(bullet.fontWeight, FontWeight.w400);

      // strong 未在 styleSheet 中覆盖：由 flutter_markdown 默认基样式合并 w700，
      // 叠在 w400 正文上仍应明显加粗。
      final boldStyle = _spanStyleFor(tester, '加粗文字');
      expect(boldStyle, isNotNull, reason: '加粗片段应作为独立 span 渲染');
      final bold = boldStyle!;
      expect(bold.fontSize, fAgentBody);
      expect(bold.fontWeight, FontWeight.bold,
          reason: '加粗必须比 w400 正文更重，否则正文与强调拉不开差');
    });
  });
}
