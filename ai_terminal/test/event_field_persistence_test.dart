// 事件字段的落库往返（本轮 review 发现的问题）。
//
// 症状：命令卡上的"可完整回滚 / 将在 5 台主机上执行"只存在于内存里 ——
// `_eventToJson` 没带这两个字段。重启 App、或从历史会话重新加载之后，
// 同一张卡片退化成一句普通命令，历史与用户当时看到的不是同一件事。
//
// 这类缺陷不会让任何功能报错，只会让**证据链**悄悄变薄，所以必须逐字段断言。
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/services/daos.dart';

AgentEvent _roundTrip(AgentEvent e) =>
    ConversationsDao.eventFromJson(ConversationsDao.eventToJson(e));

void main() {
  group('command 事件：安全快照字段必须落库', () {
    test('可逆性、影响面、权限处置都能往返', () {
      final e = AgentEvent.command(
        'exec_batch\n  command: systemctl restart nginx',
        hostId: 'h1',
        toolName: 'exec_batch',
        riskLevel: 'warn',
        permissionDecision: 'confirm',
        reversibility: 'partial',
        confirmContext: '将在 3 台主机上执行：web1、web2、db1',
      );

      final back = _roundTrip(e);

      expect(back.reversibility, 'partial');
      expect(back.confirmContext, '将在 3 台主机上执行：web1、web2、db1');
      expect(back.permissionDecision, 'confirm');
      expect(back.riskLevel, 'warn');
    });

    test('可逆性为 null（只读工具）时往返仍是 null，不会变成某个默认值', () {
      final e = AgentEvent.command('local_file_read\n  path: /tmp/a',
          toolName: 'local_file_read', reversibility: null);

      expect(_roundTrip(e).reversibility, isNull);
    });
  });

  group('info 事件：超时判定读字段，不读译文', () {
    test('noticeKind 能往返', () {
      final e = AgentEvent.info('⏱ 任意文案', noticeKind: 'confirm_timeout');
      expect(_roundTrip(e).noticeKind, 'confirm_timeout');
    });

    test('旧数据（没有这些键）不抛异常，字段为 null', () {
      final legacy = <String, dynamic>{
        'id': 'evt_old_1',
        'type': 'info',
        'timestamp': '2026-12-01T10:00:00.000',
        'text': '⏱ 确认超时（10 分钟无响应），已自动拒绝',
      };

      final back = ConversationsDao.eventFromJson(legacy);

      expect(back.noticeKind, isNull, reason: '旧数据只能靠文案兜底');
      expect(back.text, contains('确认超时'));
    });
  });
}
