// 真备份（优化方案 C-1）。
//
// 分两层验证：
//   1. 纯函数：哪些目标该备份、哪些不该，输出约定是否可解析
//   2. **真实 shell 执行**：生成的命令真的能复制文件，且回滚建议里的命令
//      能把文件逐字节还原 —— 这一层才是"可回滚"的实证，只测字符串不算。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/utils/rollback_advisor.dart';

ModifyTarget _fileTarget(String path) => ModifyTarget(
      type: ModifyTargetType.configFile,
      name: path,
      command: 'sed -i "s/a/b/" $path',
    );

/// 从回滚建议里取出"要执行的那一行"。
///
/// 建议文本是给人看的，命令单独占一行 —— 所以按行取，而不是在中文句子里用正则
/// 抠一段（旧写法 `执行 '(.+?)' 即可` 会在路径含单引号时提前截断）。
String _extractRestoreCommand(String suggestion) {
  for (final line in suggestion.split('\n')) {
    if (line.trimLeft().startsWith('cp -a ')) return line.trim();
  }
  fail('回滚建议里没给出可执行命令: $suggestion');
}

void main() {
  group('哪些目标该备份', () {
    test('配置文件要备份', () {
      final cmd = RollbackAdvisor.buildBackupCommand(
          _fileTarget('/etc/nginx/nginx.conf'));
      expect(cmd, isNotNull);
      expect(cmd, contains('cp -a'));
      expect(cmd, contains('BACKUP_PATH'));
    });

    test('服务 / 软件包 / 用户 / 未知 不备份', () {
      expect(
          RollbackAdvisor.buildBackupCommand(ModifyTarget(
              type: ModifyTargetType.service,
              name: 'nginx',
              command: 'systemctl restart nginx')),
          isNull);
      expect(
          RollbackAdvisor.buildBackupCommand(ModifyTarget(
              type: ModifyTargetType.package,
              name: 'nginx',
              command: 'apt install nginx')),
          isNull);
      expect(
          RollbackAdvisor.buildBackupCommand(ModifyTarget(
              type: ModifyTargetType.permission,
              name: 'deploy',
              command: 'useradd deploy')),
          isNull);
      expect(
          RollbackAdvisor.buildBackupCommand(ModifyTarget(
              type: ModifyTargetType.unknown, name: '', command: 'curl | sh')),
          isNull);
    });

    test('crontab 不走文件备份（它不是普通文件）', () {
      expect(
          RollbackAdvisor.buildBackupCommand(ModifyTarget(
              type: ModifyTargetType.configFile,
              name: 'crontab',
              command: 'crontab -e')),
          isNull);
    });

    test('含大小上限，超出则跳过而不是硬拷', () {
      final cmd = RollbackAdvisor.buildBackupCommand(
          _fileTarget('/etc/nginx/nginx.conf'))!;
      expect(cmd, contains('${RollbackAdvisor.maxBackupBytes}'));
      expect(cmd, contains('BACKUP_SKIP=too_large'));
    });
  });

  group('parseBackupPath', () {
    test('解析成功输出', () {
      expect(
          RollbackAdvisor.parseBackupPath('noise\nBACKUP_PATH=/etc/x.conf.bak.1\n'),
          '/etc/x.conf.bak.1');
    });

    test('含空格的路径不会被截断（回归：\\S+ 在第一个空格处断掉）', () {
      expect(
          RollbackAdvisor.parseBackupPath(
              'BACKUP_PATH=/var/www/my site.conf.bak.1796481988\n'),
          '/var/www/my site.conf.bak.1796481988');
    });

    test('吃掉终端输出的 \\r 与行尾空白，但保留路径内部空格', () {
      expect(
          RollbackAdvisor.parseBackupPath(
              'BACKUP_PATH=/var/www/my site.conf.bak.1\r\n'),
          '/var/www/my site.conf.bak.1');
      expect(RollbackAdvisor.parseBackupPath('BACKUP_PATH=a b c   '), 'a b c');
    });

    test('跳过 / 失败时返回 null', () {
      expect(RollbackAdvisor.parseBackupPath('BACKUP_SKIP=too_large:300000'), isNull);
      expect(RollbackAdvisor.parseBackupPath('BACKUP_SKIP=not_a_file'), isNull);
      expect(RollbackAdvisor.parseBackupPath('BACKUP_FAIL'), isNull);
      expect(RollbackAdvisor.parseBackupPath(''), isNull);
      expect(RollbackAdvisor.parseBackupPath(null), isNull);
    });
  });

  group('真实 shell 验证（POSIX）', () {
    test('备份命令真的复制文件，回滚建议里的命令能逐字节还原', () async {
      if (Platform.isWindows) return; // Windows 落盘走另一套，不在此验证

      final dir = await Directory.systemTemp.createTemp('aiterm_backup_');
      final file = File('${dir.path}/nginx.conf');
      const original = 'server {\n  listen 80;\n  server_name a.example;\n}\n';
      await file.writeAsString(original);

      final target = _fileTarget(file.path);
      final backupCmd = RollbackAdvisor.buildBackupCommand(target)!;
      final r = await Process.run('/bin/sh', ['-c', backupCmd]);
      final backupPath = RollbackAdvisor.parseBackupPath('${r.stdout}');

      expect(backupPath, isNotNull, reason: '备份命令未产出路径: ${r.stdout}${r.stderr}');
      expect(File(backupPath!).existsSync(), isTrue, reason: '备份文件不存在');

      // 模拟 AI 把配置改坏
      await file.writeAsString('BROKEN!!!');

      // 从回滚建议里取出命令并执行 —— 验证"建议本身是可执行的"，
      // 而不只是"我们知道该 cp"
      final suggestion = RollbackAdvisor.buildRollbackSuggestion(
        target,
        null,
        backupPath: backupPath,
      )!;
      final restore = await Process.run(
          '/bin/sh', ['-c', _extractRestoreCommand(suggestion)]);
      expect(restore.exitCode, 0,
          reason: '还原命令失败: ${restore.stdout}${restore.stderr}');

      expect(await file.readAsString(), original,
          reason: '还原后内容不一致，备份不是逐字节可还原');

      await dir.delete(recursive: true);
    });

    test('目标不存在时跳过，不产生任何文件', () async {
      if (Platform.isWindows) return;

      final dir = await Directory.systemTemp.createTemp('aiterm_backup_');
      final missing = '${dir.path}/nope.conf';
      final cmd = RollbackAdvisor.buildBackupCommand(_fileTarget(missing))!;
      final r = await Process.run('/bin/sh', ['-c', cmd]);

      expect(RollbackAdvisor.parseBackupPath('${r.stdout}'), isNull);
      expect('${r.stdout}', contains('not_a_file'));
      expect(dir.listSync().length, 0, reason: '不该凭空产生文件');

      await dir.delete(recursive: true);
    });

    test('超过上限的文件不备份', () async {
      if (Platform.isWindows) return;

      final dir = await Directory.systemTemp.createTemp('aiterm_backup_');
      final big = File('${dir.path}/big.conf');
      await big.writeAsString('x' * (RollbackAdvisor.maxBackupBytes + 1024));

      final cmd = RollbackAdvisor.buildBackupCommand(_fileTarget(big.path))!;
      final r = await Process.run('/bin/sh', ['-c', cmd]);

      expect(RollbackAdvisor.parseBackupPath('${r.stdout}'), isNull);
      expect('${r.stdout}', contains('too_large'));

      await dir.delete(recursive: true);
    });

    test('路径含空格也能正确备份与还原', () async {
      if (Platform.isWindows) return;

      final dir = await Directory.systemTemp.createTemp('aiterm_backup_');
      final file = File('${dir.path}/my site.conf');
      const original = 'listen 8080;\n';
      await file.writeAsString(original);

      final target = _fileTarget(file.path);
      final cmd = RollbackAdvisor.buildBackupCommand(target)!;
      final r = await Process.run('/bin/sh', ['-c', cmd]);
      final backupPath = RollbackAdvisor.parseBackupPath('${r.stdout}');

      expect(backupPath, isNotNull, reason: '含空格路径备份失败: ${r.stdout}${r.stderr}');
      // 截断的路径必须是"解析出来就是错的"而不是"看起来对" —— 断言完整路径
      expect(backupPath, startsWith('${dir.path}/my site.conf.bak.'));
      expect(File(backupPath!).existsSync(), isTrue, reason: '解析出的备份路径不存在');

      await file.writeAsString('BROKEN');
      final suggestion = RollbackAdvisor.buildRollbackSuggestion(target, null,
          backupPath: backupPath)!;
      final restore = await Process.run(
          '/bin/sh', ['-c', _extractRestoreCommand(suggestion)]);
      expect(restore.exitCode, 0,
          reason: '含空格路径还原失败: ${restore.stdout}${restore.stderr}');

      expect(await file.readAsString(), original);

      await dir.delete(recursive: true);
    });

    test('路径含单引号 / 美元符 也能还原（引用必须完整）', () async {
      if (Platform.isWindows) return;

      final dir = await Directory.systemTemp.createTemp('aiterm_backup_');
      // 单引号是单引号引用唯一的破绽；`$` 在双引号里会被展开 —— 两样都要过
      final file = File("${dir.path}/it's a \$var.conf");
      const original = 'key = value\n';
      await file.writeAsString(original);

      final target = _fileTarget(file.path);
      final cmd = RollbackAdvisor.buildBackupCommand(target)!;
      final r = await Process.run('/bin/sh', ['-c', cmd]);
      final backupPath = RollbackAdvisor.parseBackupPath('${r.stdout}');
      expect(backupPath, isNotNull, reason: '备份失败: ${r.stdout}${r.stderr}');
      expect(File(backupPath!).existsSync(), isTrue);

      await file.writeAsString('BROKEN');
      final suggestion = RollbackAdvisor.buildRollbackSuggestion(target, null,
          backupPath: backupPath)!;
      final restore = await Process.run(
          '/bin/sh', ['-c', _extractRestoreCommand(suggestion)]);
      expect(restore.exitCode, 0,
          reason: '含引号路径还原失败: ${restore.stdout}${restore.stderr}');
      expect(await file.readAsString(), original);

      await dir.delete(recursive: true);
    });
  });

  group('有备份时回滚建议优先给可执行命令', () {
    test('有 backupPath 时建议里含 cp -a', () {
      final s = RollbackAdvisor.buildRollbackSuggestion(
        _fileTarget('/etc/nginx/nginx.conf'),
        null,
        backupPath: '/etc/nginx/nginx.conf.bak.1700000000',
      )!;
      expect(s, contains('cp -a'));
      expect(s, contains('/etc/nginx/nginx.conf.bak.1700000000'));
      // 不再给"请从 git 恢复"这种没有当场可执行性的建议
      expect(s, isNot(contains('git')));
    });

    test('无 backupPath 时维持原有建议', () {
      final s = RollbackAdvisor.buildRollbackSuggestion(
        _fileTarget('/etc/nginx/nginx.conf'),
        null,
      )!;
      expect(s, contains('回滚建议'));
      expect(s, isNot(contains('cp -a')));
    });
  });
}
