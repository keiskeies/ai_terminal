import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/services/sftp_service.dart';

/// SftpEntry 时间展示串的纯函数单测（WP6）。
///
/// - [SftpEntry.displayModifiedTime]：完整 `YYYY-MM-DD HH:MM`（语义值 + tooltip）
/// - [SftpEntry.displayModifiedTimeCompact] / [formatModifiedTimeCompact]：窄面板紧凑串
SftpEntry _entry(DateTime? modified) => SftpEntry(
      name: 'a.txt',
      path: '/tmp/a.txt',
      isDirectory: false,
      modifiedTime: modified,
    );

void main() {
  group('displayModifiedTime（完整串）', () {
    test('补零：月/日/时/分不足两位补 0', () {
      expect(_entry(DateTime(2026, 3, 5, 7, 8)).displayModifiedTime,
          '2026-03-05 07:08');
    });

    test('固定 16 字符', () {
      expect(_entry(DateTime(2026, 12, 22, 14, 35)).displayModifiedTime.length,
          16);
    });

    test('午夜 00:00', () {
      expect(_entry(DateTime(2026, 1, 1, 0, 0)).displayModifiedTime,
          '2026-01-01 00:00');
    });

    test('空值返回 --', () {
      expect(_entry(null).displayModifiedTime, '--');
    });
  });

  group('formatModifiedTimeCompact（紧凑串）', () {
    final now = DateTime(2026, 12, 22, 9, 0);

    test('同年：MM-DD HH:MM（11 字符）', () {
      final s = formatModifiedTimeCompact(DateTime(2026, 12, 22, 14, 35),
          now: now);
      expect(s, '12-22 14:35');
      expect(s.length, 11);
    });

    test('同年补零', () {
      expect(
          formatModifiedTimeCompact(DateTime(2026, 3, 5, 7, 8), now: now),
          '03-05 07:08');
    });

    test('跨年：YYYY-MM-DD（10 字符，不显示时分）', () {
      final s = formatModifiedTimeCompact(DateTime(2025, 12, 31, 23, 59),
          now: now);
      expect(s, '2025-12-31');
      expect(s.length, 10);
    });

    test('空值返回 --', () {
      expect(formatModifiedTimeCompact(null, now: now), '--');
    });

    test('边界：now 所在的 1 月 1 日，上一年 12-31 仍按跨年处理', () {
      final jan1 = DateTime(2026, 1, 1, 0, 0);
      expect(formatModifiedTimeCompact(DateTime(2025, 12, 31, 23, 59), now: jan1),
          '2025-12-31');
      expect(formatModifiedTimeCompact(DateTime(2026, 1, 1, 0, 0), now: jan1),
          '01-01 00:00');
    });
  });

  group('SftpEntry.displayModifiedTimeCompact', () {
    test('与 formatModifiedTimeCompact 同口径（按当前年份）', () {
      final thisYear = DateTime.now().year;
      final sameYear = DateTime(thisYear, 12, 22, 14, 35);
      expect(_entry(sameYear).displayModifiedTimeCompact, '12-22 14:35');

      final lastYear = DateTime(thisYear - 1, 12, 22, 14, 35);
      expect(_entry(lastYear).displayModifiedTimeCompact,
          '${thisYear - 1}-12-22');
    });

    test('空值返回 --', () {
      expect(_entry(null).displayModifiedTimeCompact, '--');
    });
  });
}
