import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/models/agent_model.dart';
import 'package:ai_terminal/models/chat_session.dart';
import 'package:ai_terminal/services/observation_masking.dart';

ChatMessage _obs(String command, String output) => ChatMessage.create(
      role: 'user',
      content: ReActObservation(
        command: command,
        output: output,
        success: true,
      ).format(),
    );

ChatMessage _failedObs(String command, String output, int exitCode) =>
    ChatMessage.create(
      role: 'user',
      content: ReActObservation(
        command: command,
        output: output,
        success: false,
        exitCode: exitCode,
      ).format(),
    );

void main() {
  final big = List.generate(120, (i) => 'line $i  some diagnostic output').join('\n');

  group('旧观测 masking', () {
    test('观测少于等于 keepRecent 条时一条都不动', () {
      final msgs = <ChatMessage>[
        ChatMessage.create(role: 'system', content: 'sys'),
        for (var i = 0; i < ObservationMasking.keepRecent; i++)
          _obs('cmd$i', big),
      ];
      final snapshot = msgs.map((m) => m.content).toList();
      final r = ObservationMasking.mask(msgs);
      expect(r.masked, 0);
      expect(r.charsFreed, 0);
      expect(msgs.map((m) => m.content).toList(), snapshot);
    });

    test('超出最近 K 条的成功观测换成一行句柄', () {
      final msgs = <ChatMessage>[
        for (var i = 0; i < 6; i++) _obs('systemctl status svc$i', big),
      ];
      final originalLen = msgs.fold<int>(0, (s, m) => s + m.content.length);
      final r = ObservationMasking.mask(msgs);
      expect(r.masked, 6 - ObservationMasking.keepRecent);
      expect(ObservationMasking.isHandled(msgs[0].content), isTrue);
      // 最近 K 条仍是全文
      for (var i = 6 - ObservationMasking.keepRecent; i < 6; i++) {
        expect(msgs[i].content, startsWith('观测: 命令 `systemctl status svc$i` 执行成功\n输出:'));
      }
      final afterLen = msgs.fold<int>(0, (s, m) => s + m.content.length);
      expect(r.charsFreed, originalLen - afterLen);
      expect(r.charsFreed, greaterThan(1000));
    });

    test('句柄仍带「观测: 」前缀，且带上省略字符数与输出首行', () {
      final msgs = <ChatMessage>[
        for (var i = 0; i < 5; i++) _obs('journalctl -u nginx', big),
      ];
      ObservationMasking.mask(msgs);
      final h = msgs[0].content;
      expect(h, startsWith('观测: (已清理) '));
      // 前缀识别依赖首段仍是「观测: 」
      expect(h.startsWith('观测: '), isTrue);
      expect(h, contains('命令 `journalctl -u nginx` 执行成功'));
      expect(h, contains('输出 ${big.length + 1} 字符已省略'));
      expect(h, contains('首行: line 0  some diagnostic output'));
      expect(h.split('\n').length, 1);
    });

    test('失败观测豁免：失败现场是最高价值数据', () {
      final msgs = <ChatMessage>[
        _failedObs('make deploy', 'fatal: Permission denied\nmake: *** [x] Error 1', 2),
        for (var i = 0; i < 5; i++) _obs('ls /tmp', big),
      ];
      ObservationMasking.mask(msgs);
      expect(ObservationMasking.isHandled(msgs[0].content), isFalse);
      expect(msgs[0].content, contains('Permission denied'));
    });

    test('短观测不动，避免为几十字符多塞一行句柄', () {
      final msgs = <ChatMessage>[
        for (var i = 0; i < 5; i++) _obs('pwd', '/home/app'),
      ];
      final r = ObservationMasking.mask(msgs);
      expect(r.masked, 0);
      expect(msgs[0].content, startsWith('观测: 命令 `pwd` 执行成功'));
    });

    test('多行命令的观测不处理（句柄塞不进命令原文）', () {
      const multiline = 'tool_call\n  key: value\n  other: 1';
      final msgs = <ChatMessage>[
        for (var i = 0; i < 5; i++) _obs(multiline, big),
      ];
      final r = ObservationMasking.mask(msgs);
      expect(r.masked, 0);
      expect(msgs[0].content, contains(multiline));
    });

    test('重复 mask 幂等：句柄不会被二次清理', () {
      final msgs = <ChatMessage>[
        for (var i = 0; i < 8; i++) _obs('df -h', big),
      ];
      final first = ObservationMasking.mask(msgs);
      expect(first.masked, greaterThan(0));
      final snapshot = msgs.map((m) => m.content).toList();
      final second = ObservationMasking.mask(msgs);
      expect(second.masked, 0);
      expect(msgs.map((m) => m.content).toList(), snapshot);
    });

    test('非观测消息（用户原话）不受影响', () {
      final msgs = <ChatMessage>[
        ChatMessage.create(role: 'user', content: '记住：不要动生产库 $big'),
        ChatMessage.create(role: 'system', content: 'sys'),
        for (var i = 0; i < 5; i++) _obs('uptime', big),
      ];
      ObservationMasking.mask(msgs);
      expect(msgs[0].content, startsWith('记住：不要动生产库'));
    });

    test('句柄按 rune 截断，不劈开 emoji', () {
      const emojiCmd = 'echo 🚀🚀🚀';
      final msgs = <ChatMessage>[
        for (var i = 0; i < 5; i++) _obs('$emojiCmd ${'x' * 400}', big),
      ];
      ObservationMasking.mask(msgs);
      final h = msgs[0].content;
      // 截断只发生在末尾，前面结构完整
      expect(ObservationMasking.isHandled(h), isTrue);
      expect(h.runes.last, isNot(0xD800)); // 不留下半截代理对
    });
  });
}
