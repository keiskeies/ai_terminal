import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/command_snippet.dart';
import 'package:ai_terminal/models/runbook.dart';

/// 占位符的列出/校验/替换三个口径必须一致（见 lib/utils/template_vars.dart）。
///
/// 这些用例锁的是"静默执行带花括号的命令"这一类 bug：断言不是"结果对不对"，
/// 而是"没填的东西绝不会悄悄消失或原样溜过去"。
void main() {
  Runbook mk(String content) => Runbook.create(
        id: 'rb-1',
        name: 't',
        icon: '🧪',
        type: RunbookType.command,
        category: RunbookCategory.maintenance,
        content: content,
      );

  group('变量识别', () {
    test('规范变量按出现顺序去重', () {
      expect(mk('cd {{dir}} && ls {{dir}} ; tail {{log}}').getAllVariables(),
          ['dir', 'log']);
    });

    test('写法不规范的占位符必须被当成变量，不能静默漏过', () {
      // 早先 \w+ 认不出这些：既不要求填写，也替换不掉，字面量直接进 shell。
      final rb = mk('systemctl restart {{app svc}} ; cat {{db.host}}');
      expect(rb.getAllVariables(), ['app svc', 'db.host']);
      expect(rb.hasUnfilledVariables({}), isTrue);
      expect(rb.resolveContent({}), contains('{{app svc}}'),
          reason: '没填就原样留着，绝不能替换成空串');
    });

    test('{{}}（JSON 片段常见）不算变量，也不得被替换', () {
      final rb = mk('curl -d \'{"a": {{}}}\' {{host}}');
      expect(rb.getAllVariables(), ['host']);
      expect(rb.resolveContent({'host': 'web1'}),
          'curl -d \'{"a": {{}}}\' web1');
    });
  });

  group('替换', () {
    test('同名多次出现全部替换，未提供的原样保留', () {
      final rb = mk('cd {{dir}} && ./deploy.sh {{dir}} --extra {{other}}');
      expect(rb.resolveContent({'dir': '/srv/app'}),
          'cd /srv/app && ./deploy.sh /srv/app --extra {{other}}');
    });

    test('空值等同没填：不得把命令缩短成另一条命令', () {
      // `rm -rf {{dir}}` 若被替换成 `rm -rf`，比执行失败危险得多。
      final rb = mk('rm -rf {{dir}}');
      expect(rb.hasUnfilledVariables({'dir': '   '}), isTrue);
      expect(rb.resolveContent({'dir': '   '}), 'rm -rf {{dir}}');
    });

    test('报错列出的未填变量与判定同一口径', () {
      // 调用方普遍是"先判定再列出缺哪些"。两处判据不同就会出现"说有未填、
      // 列出来却是空"的自相矛盾提示，所以列表必须由同一份判据产生。
      final rb = mk('systemctl restart {{svc}} -n {{ns}} --config {{cfg}}');
      expect(rb.unfilledVariables({'svc': 'nginx', 'cfg': '  '}), ['ns', 'cfg'],
          reason: '空白值与缺失同样算未填，都要列出来');
      expect(rb.unfilledVariables({'svc': 'nginx'}), ['ns', 'cfg']);
      expect(
          rb.unfilledVariables({
            'svc': 'nginx',
            'ns': 'prod',
            'cfg': '/etc/nginx/nginx.conf'
          }),
          isEmpty);
    });

    test('值里的特殊字符按字面替换，不当作再次展开', () {
      final rb = mk('echo {{msg}}');
      expect(rb.resolveContent({'msg': r'{{msg}} $HOME `id`'}),
          r'echo {{msg}} $HOME `id`',
          reason: '替换一次即止，避免自引用变量造成展开成环');
    });

    test('花括号不配对时不动原文', () {
      final rb = mk('awk \'{print \$1}\' {{dir}}');
      expect(rb.getAllVariables(), ['dir']);
      expect(rb.resolveContent({'dir': '/tmp'}), 'awk \'{print \$1}\' /tmp');
    });
  });

  group('片段与模板共用同一口径', () {
    test('snippet 的畸形占位符同样被拦下', () {
      final s = CommandSnippet.create(
          id: 's1', name: 'n', command: 'kubectl get pods -n {{ns name}}');
      expect(s.getAllVariables(), ['ns name']);
      expect(s.hasUnfilledVariables({'ns': 'prod'}), isTrue,
          reason: '只给了 ns 而模板写的是 "ns name" —— 必须算没填');
      expect(s.resolveCommand({'ns': 'prod'}),
          contains('{{ns name}}'),
          reason: '没填的占位符不得消失');
    });
  });
}
