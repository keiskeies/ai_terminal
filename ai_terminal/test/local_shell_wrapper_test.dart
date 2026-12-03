import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/local_terminal_service.dart';

/// 在 bash 中执行包装串。
///
/// Windows 上的 `bash` 通常是 WSL 启动器：`bash -c` 会把 `;` 分隔的各段
/// 分开执行，赋值不跨段保留，`MARKER:$var` 会展开成空标记；`bash <脚本路径>`
/// 又不接受 Windows 路径。`bash -s` 从 stdin 读同一段脚本，两种平台语义一致。
Future<({int exitCode, String stdout, String stderr})> _runBashScript(
    String script) async {
  final process = await Process.start('bash', ['-s']);
  // WSL 启动器可能向 stderr 写本地代码页告警（非 UTF-8），只关心 marker 的
  // ASCII 输出，允许替换非法字节，避免整条用例被解码异常打断。
  const decoder = Utf8Decoder(allowMalformed: true);
  final outFuture = process.stdout.transform(decoder).join();
  final errFuture = process.stderr.transform(decoder).join();
  process.stdin.write(script);
  await process.stdin.close();
  final code = await process.exitCode;
  return (exitCode: code, stdout: await outFuture, stderr: await errFuture);
}

/// 本地 shell 包装命令的退出码标记（R6 按 shell 分支 / R8 标记必须带数字）。
///
/// 真机缺陷：PowerShell 分支原来是 `echo "MARKER\$LASTEXITCODE"`，而 cmdlet 不设置
/// `$LASTEXITCODE`，渲染出的 `EXITCODE_1:` 冒号后没有数字，完成判定按 `EXITCODE_1:\d+`
/// 匹配（这条严格形状是为了不吃命令回显）→ 每条 cmdlet 都白等满 60 秒并记成失败，
/// 面板显示"0 成功 4 失败"而终端里输出全对。
void main() {
  group('windowsShellLaunch', () {
    test('PowerShell 探测成功才启用 PowerShell 包装', () {
      final launch =
          LocalTerminalService.windowsShellLaunch(powerShellAvailable: true);
      expect(launch.shell, 'cmd.exe');
      expect(launch.args, ['/K', 'powershell.exe', '-NoLogo']);
      expect(launch.isPowerShell, isTrue);
    });

    test('PowerShell 文件存在但无法执行时回退 cmd 包装', () {
      final launch =
          LocalTerminalService.windowsShellLaunch(powerShellAvailable: false);
      expect(launch.shell, 'cmd.exe');
      expect(launch.args, isEmpty);
      expect(launch.isPowerShell, isFalse);
    });
  });

  group('wrapCommandWithExitMarker', () {
    test(r'bash 分支用 $? 且不置空 LASTEXITCODE', () {
      final w = LocalTerminalService.wrapCommandWithExitMarker(
        'uptime',
        'EXITCODE_3:',
        isWindows: false,
        isPowerShell: false,
      );
      expect(w, 'uptime; echo "EXITCODE_3:\$?"');
    });

    test(r'单行命令的 echo 留在同一行，不占 tty 输入队列', () {
      // 分成两行时，`echo ...` 这一行会滞留在 tty 输入队列里。
      // sudo 随后读 /dev/tty 拿密码，就把 marker 行当成第一次密码尝试吃掉：
      // 界面表现为"对不起，请重试"，marker 也永远不出现。
      final w = LocalTerminalService.wrapCommandWithExitMarker(
        'sudo apt update',
        'EXITCODE_1:',
        isWindows: false,
        isPowerShell: false,
      );
      expect(w.split('\n').length, 1, reason: '单行命令不能拆成两行');
      expect(w, contains(r'; echo "EXITCODE_1:$?"'));
    });

    test(r'heredoc 多行命令的 echo 仍必须另起一行', () {
      // 反过来：接在 EOF 后面会让结束标记失效，文件写入永远等不完
      final w = LocalTerminalService.wrapCommandWithExitMarker(
        'cat > /tmp/a <<EOF\nhi\nEOF',
        'EXITCODE_1:',
        isWindows: false,
        isPowerShell: false,
      );
      expect(w, endsWith('\necho "EXITCODE_1:\$?"'));
    });

    test('反斜杠换行折叠后的后台运算符在包装前拒绝', () {
      expect(
        () => LocalTerminalService.wrapCommandWithExitMarker(
          'echo ok \\\n&',
          'EXITCODE_1:',
          isWindows: false,
          isPowerShell: false,
        ),
        throwsStateError,
      );
    });

    test('多行命令末尾注释续行未闭合时拒绝追加 marker', () {
      expect(
        () => LocalTerminalService.wrapCommandWithExitMarker(
          'echo ok\n# note \\',
          'EXITCODE_1:',
          isWindows: false,
          isPowerShell: false,
        ),
        throwsStateError,
      );
    });

    test('正常反斜杠续行仍可执行并输出 marker', () async {
      final wrapped = LocalTerminalService.wrapCommandWithExitMarker(
        'echo ok \\\n  done',
        'EXITCODE_CONTINUATION:',
        isWindows: false,
        isPowerShell: false,
      );
      final result = await _runBashScript(wrapped);
      expect(result.exitCode, 0, reason: result.stderr);
      expect(result.stdout, contains('EXITCODE_CONTINUATION:0'));
    });

    test('POSIX 行尾注释不会吞掉 marker', () async {
      final wrapped = LocalTerminalService.wrapCommandWithExitMarker(
        'printf "ok # literal" # trailing comment',
        'EXITCODE_COMMENT:',
        isWindows: false,
        isPowerShell: false,
      );
      final result = await _runBashScript(wrapped);
      expect(result.exitCode, 0, reason: result.stderr);
      expect(result.stdout, contains('ok # literal'));
      expect(result.stdout, contains('EXITCODE_COMMENT:0'));
    });

    test('POSIX 注释前悬空运算符拒绝包装，避免 assignment 伪造成功', () {
      for (final command in [
        'true && # comment',
        'true || # comment',
        'printf x | # comment',
        'echo value > # comment',
      ]) {
        expect(
          () => LocalTerminalService.wrapCommandWithExitMarker(
            command,
            'EXITCODE_COMMENT:',
            isWindows: false,
            isPowerShell: false,
          ),
          throwsStateError,
          reason: command,
        );
      }
    });

    test('cmd 分支用 call echo 取新鲜 %errorlevel%（M1）', () {
      final w = LocalTerminalService.wrapCommandWithExitMarker(
        'dir',
        'EXITCODE_3:',
        isWindows: true,
        isPowerShell: false,
      );
      // 旧形状 `& echo MARKER%errorlevel%` 在解析期展开，取上一条命令的陈旧值。
      // `call echo MARKER%^errorlevel^%` 经 call 第三遍展开取新鲜值，
      // 交互 cmd 与 cmd /c 两种上下文实测均正确（设计文档事实 F）。
      expect(w, 'dir & call echo EXITCODE_3:%^errorlevel^%');
    });

    test('PowerShell 分支不再把 \$LASTEXITCODE 直接当值', () {
      final w = LocalTerminalService.wrapCommandWithExitMarker(
        'Get-Date',
        'EXITCODE_3:',
        isWindows: true,
        isPowerShell: true,
      );
      // 旧形状的确切症状：echo "MARKER:$LASTEXITCODE" 对 cmdlet 产出空标记
      expect(w, isNot(contains('EXITCODE_3:\$LASTEXITCODE"')));
      expect(w, contains(r'$?'));
      expect(w, contains('EXITCODE_3:\$__ec"'));
      // 会话级陈旧值防护：必须先置空
      expect(w, startsWith(r'$LASTEXITCODE=$null; '));
    });

    test('PowerShell 引号内与转义的 # 不作为注释', () {
      for (final command in [
        r'Write-Output "value # literal"',
        "Write-Output 'value # literal'",
        r'Write-Output value\#literal',
      ]) {
        final wrapped = LocalTerminalService.wrapCommandWithExitMarker(
          command,
          'EXITCODE_HASH:',
          isWindows: true,
          isPowerShell: true,
        );
        expect(wrapped, contains('EXITCODE_HASH:\$__ec"'));
      }
    });

    test('PowerShell 行尾注释安全拒绝而非吞掉 marker', () {
      for (final command in [
        'Get-Date # trailing comment',
        r'Write-Output "$(Write-Output value # interpolation comment)"',
        'Get-Date <# block comment #>',
      ]) {
        expect(
          () => LocalTerminalService.wrapCommandWithExitMarker(
            command,
            'EXITCODE_HASH:',
            isWindows: true,
            isPowerShell: true,
          ),
          throwsStateError,
          reason: command,
        );
      }
    });

    group('真在 PowerShell 里跑一遍（Windows 才跑）', () {
      Future<int?> runAndDetect(String command, String marker) async {
        final wrapped = LocalTerminalService.wrapCommandWithExitMarker(
          command,
          marker,
          isWindows: true,
          isPowerShell: true,
        );
        final r = await Process.run(
          'powershell.exe',
          ['-NoProfile', '-NonInteractive', '-Command', wrapped],
        );
        final out = '${r.stdout}';
        // R8 的完成判定正则必须能吃下这行，否则就是原来的挂死路径
        expect(RegExp('${RegExp.escape(marker)}\\d+').hasMatch(out), isTrue,
            reason: 'marker 未带数字，output=${out.trim()}');
        final digits =
            RegExp('${RegExp.escape(marker)}(\\d+)').firstMatch(out)?.group(1);
        return digits == null ? null : int.parse(digits);
      }

      test('cmdlet 成功 → 0（旧形状这里产出空标记）', () async {
        expect(await runAndDetect('Get-Date', 'EXITCODE_91:'), 0);
      }, skip: !Platform.isWindows);

      test('原生命令非零退出 → 保留准确码', () async {
        expect(await runAndDetect('cmd /c exit 7', 'EXITCODE_92:'), 7);
      }, skip: !Platform.isWindows);

      test('cmdlet 失败 → 非零', () async {
        expect(await runAndDetect('Get-ChildItem ZzzNotExist', 'EXITCODE_93:'),
            isNonZero);
      }, skip: !Platform.isWindows);

      test('上一条原生命令的陈旧非零值不串到下一条 cmdlet', () async {
        // 会话内先让 native 留一个 7，再跑一条失败的 cmdlet：应报 1 而不是 7
        final wrapped = LocalTerminalService.wrapCommandWithExitMarker(
          'cmd /c exit 7',
          'EXITCODE_94:',
          isWindows: true,
          isPowerShell: true,
        );
        final first = await Process.run('powershell.exe',
            ['-NoProfile', '-NonInteractive', '-Command', wrapped]);
        expect(RegExp('EXITCODE_94:7').hasMatch('${first.stdout}'), isTrue);
        // 第二条复用同一会话变量语义（新的 powershell 进程自然为 null，
        // 这里检验的是同一条命令内 native→cmdlet 的组合形状）
        final combo = LocalTerminalService.wrapCommandWithExitMarker(
          'cmd /c exit 0; Get-ChildItem ZzzNotExist',
          'EXITCODE_95:',
          isWindows: true,
          isPowerShell: true,
        );
        final second = await Process.run('powershell.exe',
            ['-NoProfile', '-NonInteractive', '-Command', combo]);
        expect(
            RegExp('EXITCODE_95:(\\d+)')
                .firstMatch('${second.stdout}')
                ?.group(1),
            '1',
            reason: 'cmdlet 失败不能被前一条原生命令的 0 冒充成功');
      }, skip: !Platform.isWindows);
    });
  });
}
