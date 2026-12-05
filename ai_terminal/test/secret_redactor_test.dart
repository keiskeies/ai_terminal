import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/core/secret_redactor.dart';

void main() {
  group('SecretRedactor.redact - 命令中的凭据', () {
    test('mysql -p 紧贴口令被替换', () {
      final out = SecretRedactor.redact('mysql -uroot -pS3cret! -e "select 1"');
      expect(out, isNot(contains('S3cret!')));
      expect(out, contains('-p***'));
      // 结构与其余参数保持可读
      expect(out, contains('mysql'));
      expect(out, contains('-uroot'));
    });

    test('--password= 形式被替换', () {
      final out = SecretRedactor.redact('mysqldump --password=Hunter2 mydb');
      expect(out, isNot(contains('Hunter2')));
      expect(out, contains('--password=***'));
    });

    test('--password 空格形式被替换', () {
      final out = SecretRedactor.redact('redis-cli --password foobar ping');
      expect(out, isNot(contains('foobar')));
    });

    test('环境变量赋值被替换，键名保留', () {
      final out =
          SecretRedactor.redact('export AWS_SECRET_ACCESS_KEY=AKIAIOSFODNN7');
      expect(out, isNot(contains('AKIAIOSFODNN7')));
      expect(out, contains('AWS_SECRET_ACCESS_KEY'));
    });

    test('API_KEY 赋值被替换', () {
      final out = SecretRedactor.redact('API_KEY=abc123xyz cmd');
      expect(out, isNot(contains('abc123xyz')));
      expect(out, contains('API_KEY'));
    });

    test('Authorization 头整段值被替换（不止 Bearer 一词）', () {
      const cmd =
          'curl -H "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.abc.def" https://api.x/y';
      final out = SecretRedactor.redact(cmd);
      expect(out, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
      expect(out, isNot(contains('abc.def')));
      expect(out, contains('***'));
    });

    test('URL 内嵌用户名口令只遮蔽口令', () {
      final out = SecretRedactor.redact('curl https://alice:pw123@api.example.com/x');
      expect(out, isNot(contains('pw123')));
      expect(out, contains('alice:***@'));
    });

    test('URL query token 被替换，其余参数保留', () {
      final out =
          SecretRedactor.redact('curl "https://api/x?token=abc123&page=2"');
      expect(out, isNot(contains('abc123')));
      expect(out, contains('token=***'));
      expect(out, contains('page=2'));
    });

    test('PEM 私钥整块被替换', () {
      const pem = 'cat key\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow\n-----END RSA PRIVATE KEY-----';
      final out = SecretRedactor.redact(pem);
      expect(out, isNot(contains('MIIEow')));
      expect(out, contains('私钥已脱敏'));
      // 命令本身仍在，审计可读
      expect(out, contains('cat key'));
    });

    test('JWT 字面量被替换', () {
      final out = SecretRedactor.redact(
          'token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U');
      expect(out, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
    });
  });

  group('SecretRedactor.redact - 不误伤普通命令', () {
    test('ls -la 原样保留', () {
      expect(SecretRedactor.redact('ls -la /tmp'), 'ls -la /tmp');
    });

    test('git status 原样保留', () {
      expect(SecretRedactor.redact('git status'), 'git status');
    });

    test('echo -p abc 不被当成 -p 口令（-p 后是空格）', () {
      final out = SecretRedactor.redact('echo -p abc');
      expect(out, contains('abc'));
      expect(out, isNot(contains('-p***')));
    });

    test('幂等：重复脱敏结果不变', () {
      const cmd = 'mysql -uroot -pS3cret! -e "select 1"';
      final once = SecretRedactor.redact(cmd);
      final twice = SecretRedactor.redact(once);
      expect(twice, once);
    });

    test('空串安全', () {
      expect(SecretRedactor.redact(''), '');
    });
  });

  group('SecretRedactor.redactOutput - 敏感输出整段省略', () {
    test('cat ~/.ssh/id_rsa 的输出被省略', () {
      final out = SecretRedactor.redactOutput(
          'cat ~/.ssh/id_rsa', '-----BEGIN OPENSSH PRIVATE KEY-----\nabc');
      expect(out, contains('敏感命令输出已省略'));
      expect(out, isNot(contains('OPENSSH')));
      expect(out, contains('sha256:'));
    });

    test('env 的输出被省略', () {
      final out = SecretRedactor.redactOutput(
          'env', 'PATH=/usr/bin\nDB_PASSWORD=hunter2');
      expect(out, isNot(contains('hunter2')));
      expect(out, contains('敏感命令输出已省略'));
    });

    test('kubectl get secret 的输出被省略', () {
      final out = SecretRedactor.redactOutput(
          'kubectl get secret db -o yaml', 'data:\n  password: aHVudGVyMg==');
      expect(out, isNot(contains('aHVudGVyMg==')));
    });

    test('同一输出的指纹稳定（可做一致性比对）', () {
      final a = SecretRedactor.redactOutput('env', 'X=1');
      final b = SecretRedactor.redactOutput('env', 'X=1');
      expect(a, b);
    });

    // 存量清洗会对同一行反复调用。若不短路，占位符会被当成原始输出再摘要：
    // "字符数"变成占位符自身长度、"sha256" 每次都变 —— 既永久丢失原始长度
    // 与指纹，又让清洗每次启动都判定"有变化"而重写全表。
    test('幂等：对已省略的输出再次脱敏结果不变', () {
      const cmd = 'env';
      const raw = 'AWS_SECRET_ACCESS_KEY=abcdefghijklmnop';
      final once = SecretRedactor.redactOutput(cmd, raw);
      final twice = SecretRedactor.redactOutput(cmd, once);
      final thrice = SecretRedactor.redactOutput(cmd, twice);
      expect(twice, once);
      expect(thrice, once);
      // 原始长度必须被保留下来（这正是"只留长度+指纹"的意义）
      expect(once, contains('${raw.length} 字符'));
    });

    test('普通命令输出原样保留', () {
      expect(SecretRedactor.redactOutput('ls -la', 'total 0'), 'total 0');
    });

    test('普通命令输出里的偶发凭据仍会被脱敏', () {
      final out = SecretRedactor.redactOutput(
          'echo hello', 'PASSWORD=topsecret');
      expect(out, isNot(contains('topsecret')));
    });
  });
}
