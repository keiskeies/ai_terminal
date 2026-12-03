import 'dart:async';
import 'dart:typed_data';

import 'package:ai_terminal/models/verification_report.dart';
import 'package:ai_terminal/services/agent_engine.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/verification_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// 以“命令片段 → 结果”脚本化的执行器，避免测试依赖真实主机
class _FakeExecutor implements CommandExecutor {
  final List<({String match, CommandResult result})> rules;
  _FakeExecutor(this.rules);

  @override
  bool get isConnected => true;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  void writeToTerminal(String data) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    for (final rule in rules) {
      if (command.contains(rule.match)) return rule.result;
    }
    return CommandResult(
      stdout: '',
      stderr: 'unmatched: $command',
      exitCode: 1,
      duration: Duration.zero,
    );
  }

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      CommandResult(
        stdout: '',
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );

  @override
  Future<String> runOnce(String command,
          {Duration timeout = const Duration(seconds: 5)}) async =>
      '';
}

CommandResult _ok(String stdout) => CommandResult(
      stdout: stdout,
      stderr: '',
      exitCode: 0,
      duration: Duration.zero,
    );

CommandResult _fail(String stdout) => CommandResult(
      stdout: stdout,
      stderr: '',
      exitCode: 1,
      duration: Duration.zero,
    );

void main() {
  test('service 检查按 systemctl 输出判定通过/失败', () async {
    final svc = VerificationService();
    final exec = _FakeExecutor([
      (match: 'systemctl is-active nginx', result: _ok('active\n')),
      (match: 'systemctl is-active dead', result: _fail('inactive\n')),
    ]);

    final report = await svc.run(
      checks: const [
        VerificationCheck(
            type: VerificationCheckType.service, target: 'nginx'),
        VerificationCheck(
            type: VerificationCheckType.service, target: 'dead'),
      ],
      executor: exec,
      isLocal: false,
      hostId: 'h1',
    );

    expect(report.items[0].status, VerificationItemStatus.passed);
    expect(report.items[1].status, VerificationItemStatus.failed);
    expect(report.passedCount, 1);
    expect(report.failedCount, 1);
    expect(report.allPassed, isFalse);
  });

  test('port/http/config/log/process/disk 均返回结构化 expected/actual', () async {
    final exec = _FakeExecutor([
      (match: 'ss -lnt', result: _ok('LISTEN 0 128 0.0.0.0:22 0.0.0.0:*')),
      (match: 'curl', result: _ok('200 0.012\n')),
      // pgrep 命令的参数里也包含 nginx，必须先于 nginx 规则匹配
      (match: 'pgrep', result: _ok('2\n')),
      (match: 'nginx', result: _ok('syntax is ok')),
      (match: 'tail -n 50', result: _ok('ERROR: boom')),
      (match: 'df -P', result: _ok('/dev/sda1 100 95 5 95% /')),
    ]);
    final report = await VerificationService().run(
      checks: const [
        VerificationCheck(type: VerificationCheckType.port, target: '22'),
        VerificationCheck(
            type: VerificationCheckType.http,
            target: 'http://127.0.0.1/health'),
        VerificationCheck(
            type: VerificationCheckType.config,
            target: '/etc/nginx/nginx.conf'),
        VerificationCheck(
            type: VerificationCheckType.log, target: '/var/log/app.log'),
        VerificationCheck(
            type: VerificationCheckType.process, target: 'nginx'),
        VerificationCheck(
            type: VerificationCheckType.disk, target: '/', threshold: 90),
      ],
      executor: exec,
      isLocal: false,
      hostId: 'h1',
    );

    expect(report.items[0].status, VerificationItemStatus.passed);
    expect(report.items[1].status, VerificationItemStatus.passed);
    expect(report.items[2].status, VerificationItemStatus.passed);
    // 日志含 ERROR → 失败
    expect(report.items[3].status, VerificationItemStatus.failed);
    expect(report.items[4].status, VerificationItemStatus.passed);
    // 95% > 90% → 失败
    expect(report.items[5].status, VerificationItemStatus.failed);
    expect(report.items.every((e) => e.expected.isNotEmpty), isTrue);
  });

  test('无法验证的环境返回 unsupported，不得算通过', () async {
    final report = await VerificationService().run(
      checks: const [
        VerificationCheck(
            type: VerificationCheckType.config, target: '/tmp/app.txt'),
        VerificationCheck(
            type: VerificationCheckType.service, target: 'nginx'),
      ],
      executor: null,
      isLocal: false,
      hostId: 'h1',
    );
    expect(report.items[0].status, VerificationItemStatus.unsupported);
    expect(report.items[1].status, VerificationItemStatus.unsupported);
    expect(report.allPassed, isFalse);
    expect(report.hasUnresolved, isTrue);
    expect(report.unsupportedCount, 2);
  });

  test('finish 验证门：声明未验证或重试耗尽后放行', () {
    expect(
      AgentEngine.shouldBlockFinishForVerification(
        hasUnverifiedChanges: true,
        declaredUnverified: false,
        retryCount: 0,
      ),
      isTrue,
    );
    // 模型明确声明“未独立验证” → 放行（但操作单会标记未验证）
    expect(
      AgentEngine.shouldBlockFinishForVerification(
        hasUnverifiedChanges: true,
        declaredUnverified: true,
        retryCount: 0,
      ),
      isFalse,
    );
    // 重试耗尽 → 放行
    expect(
      AgentEngine.shouldBlockFinishForVerification(
        hasUnverifiedChanges: true,
        declaredUnverified: false,
        retryCount: AgentEngine.maxVerifyFinishRetries,
      ),
      isFalse,
    );
    // 没有变更 → 不拦
    expect(
      AgentEngine.shouldBlockFinishForVerification(
        hasUnverifiedChanges: false,
        declaredUnverified: false,
        retryCount: 0,
      ),
      isFalse,
    );
  });

  test('command 检查拒绝非只读命令', () async {
    final exec = _FakeExecutor([]);
    final report = await VerificationService().run(
      checks: const [
        VerificationCheck(
            type: VerificationCheckType.command, target: 'rm -rf /tmp/x'),
        VerificationCheck(
            type: VerificationCheckType.command, target: 'uptime'),
      ],
      executor: exec,
      isLocal: false,
      hostId: 'h1',
    );
    expect(report.items[0].status, VerificationItemStatus.unsupported);
    expect(report.items[0].unsupportedReason, contains('只读'));
    // 只读命令交给执行器；假执行器未匹配 → 失败（不是通过）
    expect(report.items[1].status, VerificationItemStatus.failed);
  });
}
