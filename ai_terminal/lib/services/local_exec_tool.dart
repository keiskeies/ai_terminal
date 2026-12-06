import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;

import '../core/safety_guard.dart';
import '../core/ui_text.dart';
import '../utils/audit_logger.dart';
import '../utils/local_shell.dart';
import '../utils/tool_args_parser.dart';
import 'agent_tool.dart';
import 'tool_capabilities.dart';
import 'command_executor.dart';
import 'change_window_service.dart';
import 'local_access.dart';
import 'local_file_policy.dart';
import '../core/l10n_holder.dart';

/// 在运行 App 的本机执行命令 — 只对 SSH 会话暴露。
///
/// 远程会话里 `动作: execute` 固定打到服务器；本机 Docker Desktop、盘符路径、
/// 本机服务必须走这个工具。它不操作远程 executor，路径边界由 [LocalFilePolicy]
/// 与用户确认共同保证，权限档位由 [ToolKind.destructive] 驱动：
/// 只读拒绝、询问/自动确认、全自动直接执行。
class LocalExecTool extends AgentTool {
  static const String localHostId = 'local';

  final LocalFilePolicy Function() _policyLoader;
  final LocalCommandRunner _runner;

  LocalExecTool({
    LocalFilePolicy Function()? policyLoader,
    LocalCommandRunner? runner,
  })  : _policyLoader = policyLoader ?? LocalFilePolicy.load,
        _runner = runner ?? runLocalCommand;

  @override
  String get name => 'local_exec';

  @override
  ToolKind get kind => ToolKind.destructive;

  /// 命令级判定：本工具内部已按 SafetyGuard 给命令定级并做封网期检查，
  /// 引擎不能按工具级一刀切 —— 否则 `local_exec ls` 在封网期也会被拒。
  @override
  bool get mutatesTarget => false;

  /// 本机 shell 无法逐文件回滚，不能记进远程变更台账（否则回滚会打到服务器）。
  ///
  /// 因此 recordsChange 显式置 false —— 整体覆写而非改单个 getter，
  /// 保证能力矩阵是唯一事实来源（矩阵对 destructive 的默认值是 true）。
  /// 可逆性 unknown：本机命令能改什么完全取决于命令本身，本地无法判定。
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: true,
        requiresConfirm: true,
        recordsChange: false,
        reversibility: Reversibility.unknown,
      );

  @override
  String get description => '在**运行 App 的这台电脑**上执行本地命令（不是当前 SSH 服务器）。'
      'Windows 默认 PowerShell，macOS/Linux 默认 bash；用于本机 Docker Desktop、'
      '盘符路径（D:\\...）、本机文件/服务。服务器上的命令请直接用 execute，不要用本工具。'
      'cwd 必须在已授权的本地目录内；未授权时会请求用户确认。'
      '命令需要交互输入（如登录）时请改用终端。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  command: 要执行的本地命令（必填；多行命令 PowerShell/bash 用 ; 连接，cmd 用 &，不要直接换行）\n'
      '  cwd: 工作目录绝对路径（必填，必须在已授权的本地目录内）\n'
      '  timeout: 超时秒数（可选，默认 120，最大 600；大型 docker save/构建可设 300–600）\n'
      '  shell: powershell | cmd | bash | sh（可选，不填按平台默认）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'command': {
            'type': 'string',
            'description': '要在本机执行的命令，多行命令用 ; 连接成一行',
          },
          'cwd': {
            'type': 'string',
            'description': '本机工作目录绝对路径，必须在已授权目录内',
          },
          'timeout': {
            'type': 'integer',
            'minimum': 1,
            'maximum': 600,
            'description': '超时秒数，默认 120；大型导出/构建可设 300-600',
          },
          'shell': {
            'type': 'string',
            'enum': ['powershell', 'cmd', 'bash', 'sh'],
            'description': '可选；不填按平台默认（Windows=PowerShell，Unix=bash）',
          },
        },
        'required': ['command', 'cwd'],
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    if (!isLocalExecPlatformSupported()) {
      return ToolResult.failure(UiText.t(
          '当前平台不支持本机命令执行（仅支持 Windows / macOS / Linux 桌面端）。',
          'Local command execution is not supported on this platform (desktop Windows / macOS / Linux only).'));
    }

    final command = args.getString('command').trim();
    if (command.isEmpty) {
      return ToolResult.failure('参数缺失: command 为必填项');
    }

    // ── 0. 危险等级判定（最先执行）────────────────────────────
    //
    // 安全审查 P2：cwd 白名单只约束"在哪个目录跑"，command 仍是任意 shell。
    // SafetyGuard 过去在这里只写审计、不参与拦截，全部安全性压在
    // ToolKind.destructive 的用户确认上。本机命令没有远端隔离，因此补一道
    // 独立门控：blocked 级命令直接拒绝，且必须放在目录授权/创建之前 ——
    // 否则一条删根命令会先弹"是否授权该目录"再被拒绝。
    //
    // **与 SSH 门控的已知差异（有意为之）**：
    // SSH 侧走 decideCommand 矩阵，blocked 在全自动档是"执行"；这里连
    // 全自动档也拒绝。理由是远端最坏情况是重装/回滚，而本机被删根就是用户
    // 自己的机器没了，且本工具是 destructive、ask/auto 档上游本来就会弹确认，
    // 只有全自动档缺少这层兜底。代价是全自动档下 `pkill -9 x` 这类
    // "有正当用途但被归为 blocked"的命令在本机也会被拒 —— 若产品上更需要
    // "与 SSH 完全一致"，应改为复用 decideCommand 并把权限档位传进来，
    // 而不是在这里放宽。
    final safetyLevel = SafetyGuard.check(command);
    final auditMetadata = AuditLogger.commandMetadata(
      command: command,
      permissionMode: permissionMode,
    );
    if (safetyLevel == SafetyLevel.blocked) {
      final reason =
          SafetyGuard.getReasonZh(command) ?? SafetyGuard.getTipZh(safetyLevel);
      await AuditLogger.log(
        hostId: localHostId,
        command: command,
        safetyLevel: safetyLevel.name,
        output: '本机命令被安全策略拦截: $reason',
        executed: false,
        metadata: auditMetadata,
      );
      return ToolResult.failure('本机命令被安全策略拦截（${safetyLevel.name}）: $reason\n'
          '该等级的命令不会在本机执行（全自动档同样拒绝）。'
          '请改用更精确、可逆的操作，或请用户自行在终端中执行。');
    }

    // ── 0.5 封网期 ──────────────────────────────────────────
    //
    // 与 SSH 的 `execute` 同一条规则：非 safe 级命令在窗口外拒绝。
    // 这道检查原先只在 `command_runner` 里，于是封网期里换成本工具就能改
    // 本机 —— 用户以为"封网期内不会有变更"，实际只是没走那条路。
    final (windowAllowed, windowReason) =
        ChangeWindowService.checkCommand(command);
    if (!windowAllowed) {
      await AuditLogger.log(
        hostId: localHostId,
        command: command,
        safetyLevel: safetyLevel.name,
        output: '封网期拦截: ${windowReason ?? ''}',
        executed: false,
        metadata: auditMetadata,
      );
      return ToolResult.failure(
          '封网期拦截：${windowReason ?? '当前不在安全时段内'}\n'
          '只读命令仍可执行；如需变更请在安全时段内操作。');
    }

    // 审计（执行前）：即使中途崩溃或用户拒绝目录授权，也能追溯"曾发起过"
    await AuditLogger.log(
      hostId: localHostId,
      command: command,
      safetyLevel: safetyLevel.name,
      executed: false,
      metadata: auditMetadata,
    );

    final rawCwd = args.getString('cwd').trim();
    if (rawCwd.isEmpty) {
      return ToolResult.failure(
          '参数缺失: cwd 为必填项。请提供本机工作目录的绝对路径，例如 D:\\docker\\images 或 /Users/me/project。');
    }
    final cwd = _expandHome(rawCwd);
    if (!p.isAbsolute(cwd)) {
      return ToolResult.failure('cwd 必须是绝对路径（收到: $rawCwd）。不要使用 . 或相对路径。');
    }

    final rawShell = args.getString('shell').trim();
    final parsedShell = parseLocalShell(rawShell);
    if (rawShell.isNotEmpty && parsedShell == null) {
      return ToolResult.failure(
          '未知 shell: $rawShell。可选 powershell / cmd / bash / sh。');
    }
    final shell = parsedShell ?? resolveDefaultLocalShell();
    if (shell == null) {
      return ToolResult.failure('当前平台没有可用的本机 shell。');
    }
    if (!isShellCompatibleWithPlatform(shell)) {
      return ToolResult.failure(
          '当前平台 ${Platform.operatingSystem} 不支持 shell=${shell.id}。'
          'Windows 请用 powershell/cmd，macOS/Linux 请用 bash/sh。');
    }
    final timeoutSeconds =
        args.getInt('timeout', defaultValue: 120).clamp(1, 600).toInt();

    // ── 1. 目录授权 + 敏感黑名单 ──────────────────────────────
    final policy = _policyLoader();
    final initial = policy.decide(cwd);
    final willCreate = !Directory(initial.resolved).existsSync();
    final decision = await authorizeLocalPath(
      rawPath: cwd,
      mode: LocalAccessMode.execute,
      access: localAccess,
      policy: policy,
      reason: 'local_exec 需要在该目录执行本机命令：${_clipForProgress(command)}'
          '${willCreate ? '（目录不存在，允许后将创建）' : ''}',
    );
    if (isTaskActive?.call() == false) {
      return ToolResult.failure('任务已取消，本机命令未执行。');
    }
    if (!decision.isAllowed) {
      final prefix = switch (decision.verdict) {
        LocalPathVerdict.sensitive => '敏感路径禁止访问',
        LocalPathVerdict.reserved => '系统保留目录',
        LocalPathVerdict.notInAllowlist => '本机目录未授权',
        LocalPathVerdict.escape => '路径跳出授权目录',
        LocalPathVerdict.allowed => '路径不可用',
      };
      return ToolResult.failure('$prefix: ${decision.resolved}\n'
          '原因: ${decision.reason ?? '未通过授权判定'}\n'
          '单次确认只对当前任务生效；也可在设置中配置长期目录，或改用远程 execute。');
    }

    final resolvedCwd = decision.resolved;
    bool authorizationStillValid() {
      if (isTaskActive?.call() == false) return false;
      final rechecked = verifyLocalPathAccess(
        rawPath: cwd,
        expectedResolved: resolvedCwd,
        mode: LocalAccessMode.execute,
        access: localAccess,
        policy: policy,
      );
      return rechecked.isAllowed && rechecked.resolved == resolvedCwd;
    }

    if (!authorizationStillValid()) {
      return ToolResult.failure('任务已取消或本机目录授权已变化，命令未执行: $resolvedCwd');
    }

    final dir = Directory(resolvedCwd);
    if (!await dir.exists()) {
      try {
        await dir.create(recursive: true);
        onProgress?.call(L10n.str.ut_cf4b2fdeb1(resolvedCwd));
      } catch (e) {
        return ToolResult.failure(L10n.str.ut_93ba05fcda(resolvedCwd, e));
      }
    }

    if (!authorizationStillValid()) {
      return ToolResult.failure('本机目录授权在创建后发生变化，命令未执行: $resolvedCwd');
    }

    // ── 3. 执行前提示 ─────────────────────────────────────────
    // 危险等级判定与"执行前"审计已前移到命令解析之后（见步骤 0）：
    // blocked 命令不能先弹出目录授权框、更不能先建目录。
    onProgress?.call(L10n.str
        .ut_bb63c6672a(localShellLabel(shell), _clipForProgress(command)));

    // ── 4. 执行 ───────────────────────────────────────────────
    LocalCommandResult result;
    try {
      result = await _runner(
        command: command,
        cwd: resolvedCwd,
        shell: shell,
        timeout: Duration(seconds: timeoutSeconds),
        cancelToken: cancelToken,
      );
    } catch (e) {
      return ToolResult.failure(
          '本机命令启动失败: $e\n命令: $command\ncwd: $resolvedCwd');
    }

    // 执行后审计：与执行前的 executed=false 形成完整链路
    final auditOutput = [
      if (result.stdout.isNotEmpty) result.stdout,
      if (result.stderr.isNotEmpty) result.stderr,
    ].join('\n');
    await AuditLogger.log(
      hostId: localHostId,
      command: command,
      safetyLevel: safetyLevel.name,
      output: _clipForAudit(auditOutput),
      executed: true,
      metadata: auditMetadata,
    );

    // ── 5. 结果反馈 ───────────────────────────────────────────
    final buffer = StringBuffer()
      ..writeln(result.success ? '本机命令执行成功' : '本机命令执行失败')
      ..writeln('平台: ${Platform.operatingSystem} / ${localShellLabel(shell)}')
      ..writeln('cwd: $resolvedCwd')
      ..writeln('退出码: ${result.exitCode}')
      ..writeln('耗时: ${result.duration.inMilliseconds}ms');
    if (result.timedOut) {
      buffer.writeln('状态: 超时（已尝试终止进程；可能有子进程残留，请检查半成品文件）');
    } else if (result.cancelled) {
      buffer.writeln('状态: 已取消');
    }

    final stdoutText = _tailOutput(
        result.stdout, result.stdoutTotalChars, result.stdoutTruncated);
    final stderrText = _tailOutput(
        result.stderr, result.stderrTotalChars, result.stderrTruncated);
    if (stdoutText.isNotEmpty) {
      buffer
        ..writeln('--- stdout ---')
        ..writeln(stdoutText);
    }
    if (stderrText.isNotEmpty) {
      buffer
        ..writeln('--- stderr ---')
        ..writeln(stderrText);
    }
    if (!result.success) {
      buffer.writeln('请检查命令语法、cwd 与 shell 选择；需要交互输入的命令请改用终端。');
    }

    if (result.success) {
      return ToolResult.success(buffer.toString());
    }
    return ToolResult.failure(buffer.toString(), output: result.stdout);
  }

  String _expandHome(String path) {
    if (path == '~' || path.startsWith('~/') || path.startsWith(r'~\')) {
      final home =
          Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        final rest = path.substring(1).replaceFirst(RegExp(r'^[/\\]'), '');
        return p.normalize(p.join(home, rest));
      }
    }
    return p.normalize(path);
  }

  String _tailOutput(String text, int totalChars, bool truncated) {
    if (text.isEmpty) return '';
    const cap = 20000;
    final clipped =
        text.length <= cap ? text : text.substring(text.length - cap);
    final wasClipped = truncated || text.length > cap;
    if (!wasClipped) return clipped;
    final original = totalChars > 0 ? totalChars : text.length;
    return '...(输出过长，仅保留最后 ${clipped.length} 字符，原 $original 字符)\n$clipped';
  }

  String _clipForAudit(String text) {
    if (text.length <= 2000) return text;
    return '...(输出过长，仅保留最后 2000 字符)\n'
        '${text.substring(text.length - 2000)}';
  }

  String _clipForProgress(String command) {
    final oneLine = command.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.length <= 160 ? oneLine : '${oneLine.substring(0, 160)}…';
  }
}
