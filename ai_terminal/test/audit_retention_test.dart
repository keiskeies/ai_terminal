// 审计保留期裁剪（优化方案 §9）。
//
// 这里只测**可测的部分**：导出内容的正确性（纯函数 + 真文件），以及"按时间
// 而不是按行数裁剪"这条策略本身。DB 增删依赖 DbInit 的加密库初始化，
// 在单测环境里跑不起来 —— 为此把这层做成薄壳：决策与序列化都在纯函数里，
// 薄的只有一句 DELETE。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/daos.dart';

Map<String, dynamic> _row(String ts, {String host = 'h1', String cmd = 'ls'}) => {
      'timestamp': ts,
      'hostId': host,
      'command': cmd,
      'safetyLevel': 'warn',
      'output': null,
      'executed': true,
    };

void main() {
  group('保留策略：按时间，不按行数', () {
    test('默认保留 90 天', () {
      // ignore: avoid_print
      expect(AuditLogsDao.retention, const Duration(days: 90));
    });

    test('磁盘保护上限只是兜底，远高于"一天就能写满"的 1000', () {
      expect(AuditLogsDao.diskGuardEntries, greaterThanOrEqualTo(10000));
      expect(AuditLogsDao.maxTrimPerRun, lessThanOrEqualTo(AuditLogsDao.diskGuardEntries));
    });
  });

  group('导出内容 = 原始记录（先导出再裁剪的前提）', () {
    test('按月份分文件', () {
      final batches = AuditLogsDao.exportBatches([
        _row('2026-11-30T10:00:00.000'),
        _row('2026-12-01T10:00:00.000'),
        _row('2026-12-05T10:00:00.000'),
      ]);

      expect(batches.keys.toSet(), {'audit-2026-11.ndjson', 'audit-2026-12.ndjson'});
      final dec = batches['audit-2026-12.ndjson']!.trim().split('\n');
      expect(dec, hasLength(2));
    });

    test('每行是完整 JSON，字段一个不少', () {
      final batches = AuditLogsDao.exportBatches([_row('2026-12-05T10:00:00.000')]);
      final line = batches['audit-2026-12.ndjson']!.trim();
      final decoded = jsonDecode(line) as Map<String, dynamic>;

      expect(decoded['hostId'], 'h1');
      expect(decoded['command'], 'ls');
      expect(decoded['safetyLevel'], 'warn');
      expect(decoded['executed'], isTrue);
      expect(decoded['timestamp'], '2026-12-05T10:00:00.000');
    });

    test('时间戳解析不出月份时不丢记录（落 unknown 桶）', () {
      final batches = AuditLogsDao.exportBatches([_row('garbage')]);
      expect(batches.keys.single, 'audit-unknown.ndjson');
      expect(batches.values.single.trim(), isNotEmpty);
    });
  });

  group('真文件追加', () {
    test('两次导出追加到同一个月的文件，不覆盖', () async {
      final dir = await Directory.systemTemp.createTemp('audit_export_');

      await AuditLogsDao.appendExport(
          dir, AuditLogsDao.exportBatches([_row('2026-12-01T00:00:00.000', cmd: 'a')]));
      await AuditLogsDao.appendExport(
          dir, AuditLogsDao.exportBatches([_row('2026-12-02T00:00:00.000', cmd: 'b')]));

      final file = File('${dir.path}/audit-2026-12.ndjson');
      final lines = await file.readAsLines();
      expect(lines, hasLength(2), reason: '追加而不是覆盖，否则历史会被上一次导出冲掉');
      expect(lines.first, contains('"a"'));
      expect(lines.last, contains('"b"'));

      await dir.delete(recursive: true);
    });
  });
}
