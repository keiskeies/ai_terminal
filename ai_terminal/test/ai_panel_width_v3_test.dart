// AI 面板宽度键 V3：v4 改成固定 436 列之后，旧键 aiPanelWidthV2 里存的老宽度
// （实测 748，占满 1269 窗口的 59%）会盖住新默认，面板被撑成一大片、工具栏
// 右侧空出近 900px。这里钉：V2 被忽略、V3 才生效，且都是真实终端页渲染结果。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/agent_provider.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/widgets/ai_prompt_input.dart';

class _NoConnectTerminalNotifier extends TerminalNotifier {
  _NoConnectTerminalNotifier(super.ref);

  @override
  Future<TerminalTab?> connectLocalTab(
    TerminalTab tab, {
    bool? hadConnectedBefore,
    int? columns,
    int? rows,
  }) async {
    tab.status = TabStatus.connected;
    state = state.copyWith(tabs: [...state.tabs]);
    return tab;
  }
}

class _SeededAgentNotifier extends AgentNotifier {}

/// 桌面 1280×800 下真实终端页里输入框的宽度。
///
/// 输入框在底坞内两侧各 14（_kAiPanelHPad），所以 面板宽 = 输入框宽 + 28。
Future<double> _inputWidth(WidgetTester tester) async {
  addTearDown(tester.view.reset);
  tester.view
    ..physicalSize = const Size(1280, 800)
    ..devicePixelRatio = 1.0
    ..padding = FakeViewPadding.zero
    ..viewPadding = FakeViewPadding.zero;

  await tester.pumpWidget(ProviderScope(
    overrides: [
      terminalProvider.overrideWith((ref) => _NoConnectTerminalNotifier(ref)),
      agentProvider.overrideWith((ref) => _SeededAgentNotifier()),
    ],
    child: MaterialApp(
      theme: AppTheme.darkTheme,
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const TerminalPage(),
      builder: (context, child) {
        final l10n =
            Localizations.of<AppLocalizations>(context, AppLocalizations);
        if (l10n != null) L10n.setup(l10n);
        return child!;
      },
    ),
  ));
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
  expect(tester.takeException(), isNull);
  return tester.getSize(find.byType(AIPromptInput)).width;
}

void main() {
  setUp(() async {
    await SettingsDao.set('aiPanelVisible', true);
    await SettingsDao.set('terminalFontSize', 14.0);
    await SettingsDao.remove('aiPanelPosition');
    await SettingsDao.remove('aiPanelWidthV3');
    await SettingsDao.remove('aiPanelWidthV2');
  });

  testWidgets('旧键 aiPanelWidthV2=748 被忽略，面板按 v4 默认 436 渲染', (tester) async {
    await SettingsDao.set('aiPanelWidthV2', 748.0);
    final inputW = await _inputWidth(tester);
    expect(inputW, closeTo(436 - 28, 1),
        reason: 'V2 里的老宽度不应再把面板撑到终端一半以上');
  });

  testWidgets('V3 键存过的宽度生效（用户拖过的宽度在 v4 下保留）', (tester) async {
    await SettingsDao.set('aiPanelWidthV3', 520.0);
    final inputW = await _inputWidth(tester);
    expect(inputW, closeTo(520 - 28, 1));
  });
}
