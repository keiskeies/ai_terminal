// Shell 参数引用 —— 这类工具的价值全在边界用例上，所以测试基本都是病态路径。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/utils/shell_quote.dart';

void main() {
  group('quote 只在必要时加引号', () {
    test('安全字符原样返回（命令保持可读）', () {
      expect(ShellQuote.quote('/etc/nginx/nginx.conf'), '/etc/nginx/nginx.conf');
      expect(ShellQuote.quote('a-b_c.d/e:f'), 'a-b_c.d/e:f');
      expect(ShellQuote.quote('/opt/app@1.2+beta'), '/opt/app@1.2+beta');
    });

    test('空串必须变成 \'\'，否则后续参数错位', () {
      expect(ShellQuote.quote(''), "''");
    });

    test('需要引用的字符一个都不放过', () {
      // 每项：含该字符就必须被引号包住
      for (final s in [
        'my site.conf', // 空格
        r'a$b', // 变量展开
        'a"b', // 双引号
        'a`b', // 命令替换
        r'a\b', // 反斜杠
        'a*b', // 通配
        'a;b', // 命令分隔
        'a&b', // 后台/与
        'a|b', // 管道
        'a>b',
        'a<b',
        'a~b',
        'a[b]',
        'a{b}',
        'a(b)',
        'a!b',
        'a#b',
        "a'b", // 单引号
        'a b\tc', // tab
      ]) {
        final q = ShellQuote.quote(s);
        expect(q, startsWith("'"), reason: '「$s」应被单引号包住，实得 $q');
        expect(q, endsWith("'"), reason: '「$s」应被单引号包住，实得 $q');
      }
    });
  });

  group('singleQuote 总是加引号', () {
    test('与既有手写实现逐字节一致', () {
      // 这三处历史代码的等价性：ssh_service / local_terminal_service / agent_tool
      expect(ShellQuote.singleQuote('/etc/nginx.conf'), "'/etc/nginx.conf'");
      expect(ShellQuote.singleQuote("it's"), r"'it'\''s'");
    });

    test('空串也加引号', () {
      expect(ShellQuote.singleQuote(''), "''");
    });
  });

  group('真实 shell 往返（引用错了这里就会红）', () {
    test('各种病态路径作为参数被 shell 原样收到', () async {
      if (Platform.isWindows) return;

      const cases = [
        '/tmp/plain.conf',
        '/tmp/my site.conf',
        "/tmp/it's here.conf",
        r'/tmp/a$b`c.conf',
        r'/tmp/back\slash.conf',
        '/tmp/star*and?mark.conf',
        '/tmp/semi;colon&amp.conf',
        "/tmp/quote'and\"double.conf",
        '/tmp/tab\there.conf',
      ];

      for (final p in cases) {
        // printf '%s' 拿到的是 shell 展开后的第一个参数 —— 直接暴露引用错误
        final r = await Process.run(
            '/bin/sh', ['-c', 'printf %s ${ShellQuote.quote(p)}']);
        expect(r.exitCode, 0, reason: '「$p」执行失败: ${r.stderr}');
        expect('${r.stdout}', p, reason: '「$p」往返后不一致');
      }
    });
  });
}
