// 批量确认的影响面文案（§8.2 / E-2）。
//
// 这条文案唯一的作用是让用户在按"批准"之前知道"这一下会打到几台"。
// 所以三个细节都不是可选项：台数不能虚高（去重）、机器要认得出（名字不是
// UUID）、单机不要多说一句（噪音盖住真风险）。
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/services/tool_orchestrator.dart';

void main() {
  setUpAll(() => L10n.setup(AppLocalizationsZh()));

  group('hostContext', () {
    test('单机 / 空列表不给影响面（一台机器不需要"影响面"）', () {
      expect(ToolDisplayFormatter.hostContext(const []), isNull);
      expect(ToolDisplayFormatter.hostContext(const ['h1']), isNull);
    });

    test('用主机名而不是 hostId', () {
      const names = {'id-a': 'web1', 'id-b': 'db1'};
      final text = ToolDisplayFormatter.hostContext(
        const ['id-a', 'id-b'],
        nameOf: (id) => names[id] ?? '',
      );

      expect(text, contains('web1'));
      expect(text, contains('db1'));
      expect(text, isNot(contains('id-a')));
      expect(text, contains('2 台'));
    });

    test('重复主机去重：台数不能虚高（exec_batch 本来就会跳过重复）', () {
      final text = ToolDisplayFormatter.hostContext(
        const ['id-a', 'id-a', 'id-b', ' id-a '],
        nameOf: (id) => id == 'id-a' ? 'web1' : 'db1',
      );

      expect(text, contains('2 台'));
      expect(text, isNot(contains('4 台')));
    });

    test('名字取不到时退回 id（不编一个名字，也不漏掉这台）', () {
      final text = ToolDisplayFormatter.hostContext(
        const ['id-a', 'id-b'],
        nameOf: (id) => id == 'id-a' ? 'web1' : '',
      );

      expect(text, contains('web1'));
      expect(text, contains('id-b'));
    });

    test('超过 3 台时给出总数（不把几十个名字堆在一行）', () {
      final text = ToolDisplayFormatter.hostContext(
        const ['a', 'b', 'c', 'd', 'e'],
        nameOf: (id) => 'h_$id',
      );

      expect(text, contains('5 台'));
      expect(text, contains('等'));
    });

    test('没有名字解析器也能用（只显示 id，不崩溃）', () {
      final text = ToolDisplayFormatter.hostContext(const ['a', 'b']);
      expect(text, isNotNull);
      expect(text, contains('2 台'));
    });
  });
}
