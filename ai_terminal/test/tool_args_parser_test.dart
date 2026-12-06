import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

void main() {
  group('ToolArgsParser', () {
    group('新格式（多行 key:value）', () {
      test('基础多行解析', () {
        final result = ToolArgsParser.parse('''
            local: /Users/x/proj/dist
            remote: /var/www/myapp
            recursive: true
        ''');
        expect(result, isNotNull);
        expect(result!['local'], '/Users/x/proj/dist');
        expect(result['remote'], '/var/www/myapp');
        expect(result['recursive'], isTrue);
      });

      test('bool false 转换', () {
        final result = ToolArgsParser.parse('recursive: false');
        expect(result, isNotNull);
        expect(result!['recursive'], isFalse);
      });

      test('int 自动转换', () {
        final result = ToolArgsParser.parse('''
            timeout: 60
            port: 8080
        ''');
        expect(result, isNotNull);
        expect(result!['timeout'], 60);
        expect(result['port'], 8080);
      });

      test('路径含空格 — 值是冒号后整行', () {
        final result = ToolArgsParser.parse('local: /Users/x/My Project/dist');
        expect(result, isNotNull);
        expect(result!['local'], '/Users/x/My Project/dist');
      });

      test('值含冒号 — 只按第一个冒号切分', () {
        final result =
            ToolArgsParser.parse('path: C:\\\\Users\\\\x\\\\file.txt');
        expect(result, isNotNull);
        expect(result!['path'], 'C:\\\\Users\\\\x\\\\file.txt');
      });

      test('exclude 字段逗号分隔转 List', () {
        final result =
            ToolArgsParser.parse('exclude: node_modules,.git,.DS_Store');
        expect(result, isNotNull);
        expect(result!['exclude'], isA<List>());
        expect((result['exclude'] as List).length, 3);
        expect((result['exclude'] as List)[0], 'node_modules');
      });

      test('hostIds 字段逗号分隔转 List', () {
        final result = ToolArgsParser.parse('hostIds: web1,web2,db1');
        expect(result, isNotNull);
        expect(result!['hostIds'], isA<List>());
        expect((result['hostIds'] as List).length, 3);
      });

      test('缩进 2 空格', () {
        final result = ToolArgsParser.parse('''
  local: /path
  remote: /remote
        ''');
        expect(result, isNotNull);
        expect(result!['local'], '/path');
      });

      test('Tab 缩进', () {
        final result = ToolArgsParser.parse('''
\tlocal: /path
\tremote: /remote
        ''');
        expect(result, isNotNull);
        expect(result!['local'], '/path');
      });

      test('空值参数 — 值为空字符串', () {
        final result = ToolArgsParser.parse('local: ');
        expect(result, isNotNull);
        expect(result!['local'], '');
      });

      test('无冒号的行 → 整块判为不可解析（不静默丢内容）', () {
        expect(
          ToolArgsParser.parse('''
            local: /path
            这是一行没有冒号的文字
            remote: /remote
        '''),
          isNull,
          reason: '逐行跳过会让模型以为整段都写进去了',
        );
      });

      test('content 写成跨行正文 → null，而不是只剩第一行', () {
        // 真机复现：22:09 那次 E2E 里 /tmp/ai_terminal_llm_cn.txt 只剩 12 字节
        // （"中文测试"），后两行 emoji/结束被当无冒号行丢掉，而 file_write 仍报 success。
        final result = ToolArgsParser.parse('''
            path: /tmp/ai_terminal_llm_cn.txt
            content: 中文测试
              emoji 😀🚀
              结束
        ''');
        expect(result, isNull);
      });

      test('content 一行内用 \\n 转义 → 正常解析（纠错提示的形状）', () {
        final result = ToolArgsParser.parse(
          r'path: /tmp/x.txt' '\n' r'content: 中文测试\nemoji 😀🚀\n结束',
        );
        expect(result, isNotNull);
        expect(result!['content'], r'中文测试\nemoji 😀🚀\n结束');
      });

      test('空字符串返回 null', () {
        expect(ToolArgsParser.parse(''), isNull);
        expect(ToolArgsParser.parse('   '), isNull);
        expect(ToolArgsParser.parse('\\n\\n'), isNull);
      });

      test('JSON 格式输入直接返回 null（已弃用 JSON）', () {
        // 用户要求彻底弃用 JSON，JSON 格式不再被识别
        // 即使输入是合法 JSON，也返回 null（强制 AI 使用多行格式）
        expect(ToolArgsParser.parse('{"local":"/path"}'), isNull);
        expect(ToolArgsParser.parse('{local: path}'), isNull);
      });
    });

    // heredoc 多行值：`content: <<EOF` … `EOF`
    //
    // 存在的理由：AI 写多行配置/脚本时，一行的 `\n` 转义既难读又易错
    // （真机上写出过 12 字节的半截文件）。heredoc 让正文原样落地。
    group('heredoc 多行值', () {
      test('基本 heredoc 解析', () {
        final result = ToolArgsParser.parse('''
  content: <<EOF
  hello world
  EOF
''');
        expect(result, isNotNull);
        expect(result!['content'], 'hello world');
      });

      test('heredoc 多行内容', () {
        final result = ToolArgsParser.parse('''
  content: <<EOF
  line1
  line2
  line3
  EOF
''');
        expect(result, isNotNull);
        expect(result!['content'], 'line1\nline2\nline3');
      });

      test('heredoc 保留空行', () {
        final result = ToolArgsParser.parse('''
  content: <<EOF
  line1

  line3
  EOF
''');
        expect(result, isNotNull);
        expect(result!['content'], 'line1\n\nline3');
      });

      test('heredoc 自动去公共缩进（dedent）', () {
        final result = ToolArgsParser.parse('''
  content: <<EOF
    server {
      listen 80;
    }
    EOF
''');
        expect(result, isNotNull);
        // 公共缩进 4 空格被去除，保留相对缩进
        expect(result!['content'], 'server {\n  listen 80;\n}');
      });

      test('heredoc 与单行参数混用', () {
        final result = ToolArgsParser.parse('''
  path: /etc/nginx/nginx.conf
  old: <<PATCH_OLD
  listen 80;
  server_name example.com;
  PATCH_OLD
  new: listen 8080;
''');
        expect(result, isNotNull);
        expect(result!['path'], '/etc/nginx/nginx.conf');
        expect(result['old'], 'listen 80;\nserver_name example.com;');
        expect(result['new'], 'listen 8080;');
      });

      test('heredoc old 和 new 都用 heredoc', () {
        final result = ToolArgsParser.parse('''
  path: /etc/nginx/nginx.conf
  old: <<EOF
  listen 80;
  server_name old.com;
  EOF
  new: <<EOF
  listen 8080;
  server_name new.com;
  EOF
''');
        expect(result, isNotNull);
        expect(result!['old'], 'listen 80;\nserver_name old.com;');
        expect(result['new'], 'listen 8080;\nserver_name new.com;');
      });

      test('heredoc 内容含特殊字符（\$、"、\\）原样保留', () {
        final result = ToolArgsParser.parse(r'''
  content: <<EOF
  #!/bin/bash
  echo "PATH is $PATH"
  echo 'Single quotes: $HOME'
  VAR="hello\nworld"
  EOF
''');
        expect(result, isNotNull);
        final content = result!['content'] as String;
        expect(content, contains(r'$PATH'));
        expect(content, contains(r'$HOME'));
        expect(content, contains('hello\\nworld'));
        expect(content, startsWith('#!/bin/bash'));
      });

      test('heredoc 空内容（marker 紧跟）', () {
        final result = ToolArgsParser.parse('''
  content: <<EOF
  EOF
''');
        expect(result, isNotNull);
        expect(result!['content'], '');
      });

      test('不同 marker 名称', () {
        final result = ToolArgsParser.parse('''
  content: <<END_MARKER
  hello
  END_MARKER
''');
        expect(result, isNotNull);
        expect(result!['content'], 'hello');
      });

      test('结束标记之后的残行不能被静默跳过', () {
        // 曾经的实现是"块里用过 heredoc 就放宽无冒号行"，结果是 old 用
        // heredoc、new 写成跨行时，new 的后半段被静默丢弃 —— patch 会把
        // 文件改坏却不报错。现在一律判不可解析，让模型重写。
        final result = ToolArgsParser.parse('''
  content: <<EOF
  hello
  EOF
  world
''');
        expect(result, isNull);
      });

      test('old 用 heredoc、new 写成跨行 → 整块不可解析（不截断）', () {
        final result = ToolArgsParser.parse('''
  path: /etc/nginx/nginx.conf
  old: <<EOF
  listen 80;
  EOF
  new: listen 8080;
    server_name new.com;
''');
        expect(result, isNull,
            reason: 'new 的第二行会被丢弃，绝不能当成功返回');
      });

      test('heredoc 未闭合 → 整块不可解析（不吞后续参数）', () {
        // 曾经的实现把剩余行全收成正文：`mode: append` 会变成文件内容，
        // 而 mode 参数消失（追加退化成覆盖）。这是数据损坏，不是降级。
        final result = ToolArgsParser.parse('''
  path: /tmp/x
  content: <<EOF
  #!/bin/bash
  echo hi
  mode: append
''');
        expect(result, isNull);
      });
    });
  });
}
