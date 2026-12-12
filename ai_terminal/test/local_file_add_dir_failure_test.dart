import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/pages/agent_settings_page.dart'
    show LocalFileAccessSection;

/// 模拟原生侧弹不出目录选择框（缺 files.user-selected entitlement 等）时，
/// 平台通道回 FlutterError 的行为，供测试注入。
class _ThrowingFilePicker extends FilePicker {
  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) async {
    throw PlatformException(
      code: 'ENTITLEMENT_NOT_FOUND',
      message: 'Either the Read-Only or Read-Write entitlement is required.',
    );
  }
}

/// 盯 R8（失败必须可见化）：点「添加目录」时，若原生侧弹不出目录选择框
/// （真机缺 files.user-selected entitlement 时，file_picker 原生侧直接
/// 回一个 FlutterError），Dart 侧必须把它变成一条可见提示，而不是“点了没反应”。
void main() {
  testWidgets('添加目录失败时给出可见提示而非静默', (tester) async {
    // 注入一个会抛错的 FilePicker，复现“原生弹不出选择框”
    FilePicker.platform = _ThrowingFilePicker();

    // 该 section 生产环境嵌在 SettingsPage 的滚动容器里；裸放会溢出且缺
    // Material 祖先，这里用 Scaffold + Material + 有界尺寸还原其宿主。
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Material(
              child: SingleChildScrollView(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    width: 400,
                    child: LocalFileAccessSection(flat: true),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('添加目录'), findsOneWidget);

    // tap 触发 getDirectoryPath → 抛错 → 走 catch 分支弹出失败提示
    await tester.tap(find.text('添加目录'));
    await tester.pumpAndSettle();

    expect(find.textContaining('添加目录失败'), findsOneWidget);
    expect(find.textContaining('ENTITLEMENT_NOT_FOUND'), findsOneWidget);
  });
}
