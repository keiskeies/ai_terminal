import 'dart:convert';
import 'dart:io';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/ui_text.dart';
import 'package:ai_terminal/core/ui_text_formats_index.dart';
import 'package:ai_terminal/l10n/app_localizations_de.dart';
import 'package:ai_terminal/l10n/app_localizations_en.dart';
import 'package:ai_terminal/l10n/app_localizations_ja.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _locales = [
  'zh',
  'en',
  'ar',
  'de',
  'es',
  'fr',
  'hi',
  'it',
  'ja',
  'ko',
  'pt',
  'ru',
  'th',
  'vi',
];

/// The 69 templated keys added for the WP6 `UiText.form` migration.
const _newKeys = <String>[
  'ut_436c253b06',
  'ut_14443d10a4',
  'ut_057c032aef',
  'ut_df2a1f4bb9',
  'ut_37be4f1b4b',
  'ut_8c223cfe78',
  'ut_b67eded604',
  'ut_7bec2c6a86',
  'ut_455c9fad7f',
  'ut_0b79dda68d',
  'ut_e8fff0e6e1',
  'ut_2db2dc2d2e',
  'ut_ecb213be11',
  'ut_a52e8cea9b',
  'ut_0464da8f80',
  'ut_156f251f93',
  'ut_ad38e892e9',
  'ut_f793cf94df',
  'ut_0b2432c174',
  'ut_1a6fa9f148',
  'ut_d66db73e0b',
  'ut_f2e7227703',
  'ut_f5dca0ca76',
  'ut_7e7f547bbb',
  'ut_1164e7921e',
  'ut_7e24652212',
  'ut_fedea5dff2',
  'ut_e826b9c4a9',
  'ut_3506538210',
  'ut_f934886ee4',
  'ut_0bc9f6f28f',
  'ut_f34252abf7',
  'ut_f6fe90082c',
  'ut_a8a15afdd0',
  'ut_6abff9600d',
  'ut_efb0437f8a',
  'ut_0d98f684d0',
  'ut_eaba8d188a',
  'ut_991093faeb',
  'ut_82d80dfa20',
  'ut_196ba15c03',
  'ut_decc8a3418',
  'ut_4e659972b5',
  'ut_0db074348d',
  'ut_fc9c3260e5',
  'ut_2048ce2045',
  'ut_a9c09b845b',
  'ut_c2d945510f',
  'ut_cbe74aa294',
  'ut_e04db2a603',
  'ut_d837653d17',
  'ut_53d970aa32',
  'ut_bf6cefbd5e',
  'ut_db5c91add3',
  'ut_aa1bb9c28a',
  'ut_d571652c5d',
  'ut_4587f8580b',
  'ut_39837a349f',
  'ut_c6c0bfc3b7',
  'ut_35ccd74646',
  'ut_f773d2b491',
  'ut_a249d72984',
  'ut_b891d1a7d0',
  'ut_a9e00840a5',
  'ut_61f963efbf',
  'ut_3db5e7039d',
  'ut_3f3ecaeb1b',
  'ut_d65709c34e',
  'ut_f7d0e8a417',
];

/// Template key derivation used by `UiText.form` (same as `UiText.t`).
String _formKey(String zh, String en) {
  final digest = sha1.convert(utf8.encode('$zh\x1f$en')).toString();
  return 'ut_${digest.substring(0, 10)}';
}

final _ph = RegExp(r'\{([A-Za-z_][A-Za-z0-9_]*)\}');

Set<String> _placeholders(String text) =>
    _ph.allMatches(text).map((m) => m.group(1)!).toSet();

Map<String, dynamic> _readArb(String locale) {
  final file = File('lib/l10n/app_$locale.arb');
  expect(file.existsSync(), isTrue,
      reason: 'run tests from ai_terminal/ (cwd=${Directory.current.path})');
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

void main() {
  tearDown(() {
    // Other tests in this process may rely on the default zh holder.
    L10n.setup(AppLocalizationsZh());
  });

  group('UiText.form', () {
    test('fills the named placeholders in zh', () {
      L10n.setup(AppLocalizationsZh());
      expect(
          UiText.form('{pending} 个待配置', '{pending} need setup', {
            'pending': 3,
          }),
          '3 个待配置');
      expect(
          UiText.form('共 {v1} 条记录', '{v1} records in total', {
            'v1': '12',
          }),
          '共 12 条记录');
    });

    test('follows the current locale through generated getters', () {
      L10n.setup(AppLocalizationsEn());
      expect(
          UiText.form('{pending} 个待配置', '{pending} need setup', {
            'pending': 3,
          }),
          '3 need setup');
      final de = () {
        L10n.setup(AppLocalizationsDe());
        return UiText.form(
            '用「{name}」的默认模型覆盖当前 {length} 个模型？',
            'Replace the current {length} models with the preset list?',
            {'name': 'GPT', 'length': 2});
      }();
      expect(de, contains('GPT'));
      expect(de, contains('2'));
      expect(de, isNot(contains('默认模型')));
      L10n.setup(AppLocalizationsJa());
      final ja = UiText.form(
          '用「{name}」的默认模型覆盖当前 {length} 个模型？',
          'Replace the current {length} models with the preset list?',
          {'name': 'GPT', 'length': 2});
      expect(ja, contains('GPT'));
      expect(ja, isNot(contains('默认模型')));
    });

    test('supports multi-placeholder conditional sentences', () {
      L10n.setup(AppLocalizationsZh());
      expect(
          UiText.form('{n} 台主机 · {ok} 成功{failedPart}{notRunPart}',
              '{n} hosts · {ok} succeeded{failedPart}{notRunPart}', {
            'n': 3,
            'ok': 2,
            'failedPart': ' · 1 失败',
            'notRunPart': '',
          }),
          '3 台主机 · 2 成功 · 1 失败');
      L10n.setup(AppLocalizationsEn());
      expect(
          UiText.form('{n} 台主机 · {ok} 成功{failedPart}{notRunPart}',
              '{n} hosts · {ok} succeeded{failedPart}{notRunPart}', {
            'n': 3,
            'ok': 3,
            'failedPart': '',
            'notRunPart': '',
          }),
          '3 hosts · 3 succeeded');
    });

    test('a migrated special key (agent_tool progress) renders arguments', () {
      L10n.setup(AppLocalizationsZh());
      expect(
          UiText.form('正在{verb} {path} ({length} 字节)...',
              '{verb} {path} ({length} bytes)...', {
            'verb': '写入',
            'path': '/tmp/a.txt',
            'length': 12,
          }),
          '正在写入 /tmp/a.txt (12 字节)...');
    });

    test('unknown template falls back to the zh template with args', () {
      L10n.setup(AppLocalizationsEn());
      expect(
          UiText.form('未知模板 {x} 结尾', 'unknown template {x} end', {
            'x': 'VALUE',
          }),
          '未知模板 VALUE 结尾');
    });

    test('missing argument does not throw and leaves the placeholder', () {
      L10n.setup(AppLocalizationsZh());
      expect(
          UiText.form('{pending} 个待配置', '{pending} need setup', {}),
          '{pending} 个待配置');
      expect(UiText.form('未知 {x}', 'unknown {x}', {}), '未知 {x}');
    });

    test('every new template key matches the hash of its pair', () {
      // The derivation must stay identical to UiText.t / kUiTextPairToKey.
      expect(_formKey('{pending} 个待配置', '{pending} need setup'),
          'ut_436c253b06');
      expect(
          _formKey(
              '用「{name}」的默认模型覆盖当前 {length} 个模型？',
              'Replace the current {length} models with the preset list?'),
          'ut_6c33ee532e');
      for (final k in _newKeys) {
        expect(kUiTextFormatKeys.contains(k), isTrue, reason: k);
      }
    });
  });

  group('ui_text_formats_index', () {
    test('covers exactly the zh ut_* messages with placeholders', () {
      final zh = _readArb('zh');
      final expected = zh.entries
          .where((e) =>
              e.key.startsWith('ut_') &&
              e.value is String &&
              _placeholders(e.value as String).isNotEmpty)
          .map((e) => e.key)
          .toSet();
      expect(kUiTextFormatKeys, expected);
      expect(kUiTextFormatKeys.length, greaterThanOrEqualTo(_newKeys.length));
      expect(uiTextFormat('ut_no_such_template', const {}), isNull);
    });

    test('the array of the 14 ARB ut_* key sets is identical', () {
      final arbs = {for (final l in _locales) l: _readArb(l)};
      final zhUt = arbs['zh']!.keys.where((k) => k.startsWith('ut_')).toSet();
      for (final l in _locales) {
        final ut = arbs[l]!.keys.where((k) => k.startsWith('ut_')).toSet();
        expect(ut, zhUt, reason: l);
      }
      for (final l in _locales) {
        for (final k in _newKeys) {
          final v = arbs[l]![k];
          expect(v, isA<String>(), reason: '$l $k');
          expect((v as String).isNotEmpty, isTrue, reason: '$l $k empty');
        }
      }
    });

    test('new ARB keys have matching placeholder metadata in all locales', () {
      final arbs = {for (final l in _locales) l: _readArb(l)};
      final zh = arbs['zh']!;
      for (final k in _newKeys) {
        final zhText = zh[k] as String;
        final names = _placeholders(zhText);
        expect(names, isNotEmpty, reason: k);
        for (final l in _locales) {
          final meta = ((arbs[l]!['@$k'] as Map?)?['placeholders']) as Map?;
          expect(meta, isNotNull, reason: '$l @$k metadata missing');
          expect(meta!.keys.toSet(), names, reason: '$l @$k placeholders');
          final text = arbs[l]![k] as String;
          // Non-zh locales may omit an unused placeholder (en for the reused
          // endpoint template drops {name}); everything used must be declared.
          expect(names.containsAll(_placeholders(text)), isTrue,
              reason: '$l $k has undeclared placeholder');
        }
      }
    });

    test('the reused endpoint template keeps its mk translations', () {
      final arbs = {for (final l in _locales) l: _readArb(l)};
      // The endpoint editor uses the hash key ut_6c33ee532e now; the old
      // ut_dc4c3efe70 entry is left untouched in the ARBs and index.
      expect((arbs['zh']!['ut_dc4c3efe70'] as String),
          (arbs['zh']!['ut_6c33ee532e'] as String));
      expect((arbs['de']!['ut_dc4c3efe70'] as String),
          (arbs['de']!['ut_6c33ee532e'] as String));
    });
  });
}
