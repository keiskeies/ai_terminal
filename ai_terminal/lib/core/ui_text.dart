import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'l10n_holder.dart';
import 'ui_text_formats_index.dart';
import 'ui_text_index.dart';

/// Runtime localization helper for strings that live outside the
/// widget/ARB layer.
///
/// Design:
/// - Full localization now goes through the 14-locale ARB set. [t] looks up
///   the (zh, en) pair in [kUiTextPairToKey] and returns the current locale's
///   translation from [kUiTextIndex].
/// - When the pair is not indexed (dynamic/interpolated strings) it delegates
///   to [L10n.str] keys where available, or falls back to the zh/en pair.
/// - Locale is taken from [L10n] when initialized; before setup, falls back
///   to zh, matching the old behavior.
class UiText {
  static bool get zh =>
      !L10n.isReady || L10n.str.localeName.toLowerCase().startsWith('zh');

  /// The current locale code (zh/en/ar/de/es/fr/hi/it/ja/ko/pt/ru/th/vi),
  /// or 'zh' when L10n is not ready yet.
  static String get _locale {
    if (!L10n.isReady) return 'zh';
    final name = L10n.str.localeName.toLowerCase();
    if (name == 'zh' || name == 'zh_cn' || name == 'zh_hans') return 'zh';
    if (name == 'en' || name == 'en_us') return 'en';
    for (final l in const [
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
    ]) {
      if (name.startsWith(l)) return l;
    }
    return 'en';
  }

  static String t(String zhText, String enText) {
    final key = kUiTextPairToKey['$zhText\x1f$enText'];
    if (key != null) {
      final rec = kUiTextIndex[key];
      if (rec != null) {
        final v = rec[_locale];
        if (v != null && v.isNotEmpty) return v;
        // fall back: en, then zh
        final en = rec['en'];
        if (en != null && en.isNotEmpty) return en;
        final zh = rec['zh'];
        if (zh != null && zh.isNotEmpty) return zh;
      }
    }
    return zh ? zhText : enText;
  }

  static String count(int n, String zhUnit, String enUnit) {
    final key = kUiTextPairToKey['$zhUnit\x1f$enUnit'];
    if (key != null) {
      final rec = kUiTextIndex[key];
      if (rec != null) {
        final v = rec[_locale];
        if (v != null && v.isNotEmpty) return '$n $v';
        final en = rec['en'];
        if (en != null && en.isNotEmpty) return '$n $en';
        final zh2 = rec['zh'];
        if (zh2 != null && zh2.isNotEmpty) return '$n $zh2';
      }
    }
    return zh ? '$n $zhUnit' : '$n $enUnit';
  }

  /// Parameterized counterpart of [t].
  ///
  /// [zhTemplate] and [enTemplate] use ARB placeholder syntax (`{name}`).
  /// The ARB key is derived from the pair exactly like [t]:
  /// `ut_ + sha1(zh + "\\x1f" + en).hex.substring(0, 10)`.
  /// [uiTextFormat] (generated from the ARBs) dispatches the key to the
  /// locale-specific generated getter, so the placeholders are filled by
  /// Flutter for all 14 locales.
  ///
  /// If the key is missing from the ARB (or an argument is missing), the zh
  /// template is filled by hand and reported once via [debugPrint]; the text
  /// is never dropped silently.
  static String form(
    String zhTemplate,
    String enTemplate,
    Map<String, Object?> args,
  ) {
    final digest = sha1.convert(utf8.encode('$zhTemplate\x1f$enTemplate')).toString();
    final key = 'ut_${digest.substring(0, 10)}';
    String? formatted;
    try {
      formatted = uiTextFormat(key, _withRepeatedPlaceholders(zhTemplate, args));
    } catch (e) {
      _warnMissingFormat(key, 'bad args: $e');
    }
    if (formatted != null && formatted.isNotEmpty) return formatted;
    _warnMissingFormat(key, 'no ARB template');
    return zhTemplate.replaceAllMapped(RegExp(r'\{(\w+)\}'), (m) {
      final v = args[m.group(1)];
      return v == null ? m.group(0)! : '$v';
    });
  }

  /// `flutter gen-l10n` names repeated placeholders `name`, `name2`, ...
  /// in first-appearance order. Callers pass the value once under `name`, so
  /// expand the base argument to those generated parameter names.
  static Map<String, Object?> _withRepeatedPlaceholders(
      String template, Map<String, Object?> args) {
    final seen = <String, int>{};
    final out = <String, Object?>{};
    for (final m in RegExp(r'\{([A-Za-z_][A-Za-z0-9_]*)\}').allMatches(template)) {
      final base = m.group(1)!;
      final n = (seen[base] ?? 0) + 1;
      seen[base] = n;
      final name = n == 1 ? base : '$base$n';
      if (args.containsKey(base)) out[name] = args[base];
    }
    args.forEach((k, v) {
      out.putIfAbsent(k, () => v);
    });
    return out;
  }

  static final Set<String> _warnedFormatKeys = <String>{};

  static void _warnMissingFormat(String key, String reason) {
    if (_warnedFormatKeys.add(key)) {
      debugPrint('UiText.form: $reason for $key; using zh template fallback');
    }
  }

  static String hostGroup(String group) =>
      group == '默认' && L10n.isReady ? L10n.str.hostDefaultGroup : group;
}
