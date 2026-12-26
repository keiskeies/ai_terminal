import 'dart:io';

import 'package:ai_terminal/core/mcp_url_security.dart';
import 'package:ai_terminal/core/security/ssh_host_key_verifier.dart';
import 'package:ai_terminal/core/startup_stages.dart';
import 'package:ai_terminal/pages/mcp_settings_page.dart';
import 'package:ai_terminal/services/mcp_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MCP 传输地址校验（http 仅回环，其余必须 https）', () {
    test('回环 http 通过', () {
      for (final raw in const [
        'http://localhost:8080/mcp',
        'http://127.0.0.1:8080/mcp',
        'http://[::1]:8080/mcp',
        'http://LOCALHOST:3000/',
        'http://localhost.:3000/',
      ]) {
        expect(mcpHttpUrlError(raw), isNull, reason: raw);
        expect(parseMcpHttpUrl(raw).host, isNotEmpty, reason: raw);
      }
    });

    test('https 通过（含非回环主机）', () {
      for (final raw in const [
        'https://example.com/mcp',
        'https://192.168.1.20:8443/mcp',
        'https://[::1]/mcp',
        'https://localhost:8443/',
      ]) {
        expect(mcpHttpUrlError(raw), isNull, reason: raw);
      }
    });

    test('非回环明文 http 被拒且提示 HTTPS', () {
      for (final raw in const [
        'http://example.com/mcp',
        'http://192.168.1.2:8080/mcp',
        'http://10.0.0.1:8080',
        'http://0.0.0.0:8080/mcp',
        'http://[::]:8080/mcp',
        'http://localhost.evil.com/mcp',
        'http://127.0.0.1.evil.com/mcp',
        'http://127.0.0.1@evil.com/mcp',
      ]) {
        final error = mcpHttpUrlError(raw);
        expect(error, isNotNull, reason: raw);
        expect(error, contains('HTTPS'), reason: raw);
      }
    });

    test('非法协议/缺 host/空值被拒', () {
      for (final raw in const [
        'ftp://example.com/mcp',
        'ws://localhost:8080/mcp',
        'example.com',
        'http:///path',
        'http://',
        '',
        '   ',
      ]) {
        final error = mcpHttpUrlError(raw);
        expect(error, isNotNull, reason: raw);
      }
    });

    test('parseMcpHttpUrl 对非回环 http 抛 ArgumentError 且带可读文案', () {
      expect(
        () => parseMcpHttpUrl('http://192.168.1.2:8080/mcp'),
        throwsA(isA<ArgumentError>().having(
            (e) => e.message.toString(), 'message', contains('HTTPS'))),
      );
      expect(
        () => parseMcpHttpUrl('not a url'),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('启动阶段隔离执行器 runStartupStages', () {
    test('单个阶段失败不抛出、不阻断后续阶段，并收集警告', () async {
      final executed = <String>[];
      final errors = <String>[];
      final warnings = await runStartupStages(
        [
          StartupStage(
              id: 'a', warning: 'A 失败', run: () async => executed.add('a')),
          StartupStage(
              id: 'b',
              warning: '本地数据加载失败，部分数据可能未显示',
              run: () async {
                executed.add('b');
                throw StateError('boom');
              }),
          StartupStage(
              id: 'c', warning: 'C 失败', run: () async => executed.add('c')),
        ],
        onError: (error, stackTrace, stage) => errors.add(stage.id),
      );

      expect(executed, ['a', 'b', 'c']);
      expect(warnings, ['本地数据加载失败，部分数据可能未显示']);
      expect(errors, ['b']);
    });

    test('多个阶段失败逐条收集，且重复警告去重', () async {
      final warnings = await runStartupStages([
        StartupStage(id: 'x', warning: 'X', run: () async => throw 'x'),
        StartupStage(id: 'y', warning: 'Y', run: () async => throw 'y'),
        StartupStage(id: 'x2', warning: 'X', run: () async => throw 'x2'),
      ]);
      expect(warnings, ['X', 'Y']);
    });

    test('全部成功时无警告', () async {
      var count = 0;
      final warnings = await runStartupStages([
        StartupStage(id: 'ok', warning: 'W', run: () async => count++),
      ]);
      expect(warnings, isEmpty);
      expect(count, 1);
    });

    test('onError 自身抛错也不得阻断后续阶段', () async {
      final executed = <String>[];
      final warnings = await runStartupStages(
        [
          StartupStage(id: 'bad', warning: 'W', run: () async => throw 'bad'),
          StartupStage(
              id: 'after', warning: 'W2', run: () async => executed.add('after')),
        ],
        onError: (e, st, s) => throw StateError('reporter broken'),
      );
      expect(executed, ['after']);
      expect(warnings, ['W']);
    });
  });

  group('SSH 主机密钥确认 handler 缺失', () {
    tearDown(() => SshHostKeyPromptService.setHandler(null));

    SshHostKeyRequest request() => const SshHostKeyRequest(
          id: 'wp4-test-1',
          alias: 'server.example.com',
          routeKey: 'direct',
          routeLabel: 'server.example.com',
          keyType: 'ssh-ed25519',
          fingerprintSha256: 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          isJumpHost: false,
        );

    test('无 handler 时返回明确拒绝结果而不是抛异常', () async {
      SshHostKeyPromptService.setHandler(null);
      final response = await SshHostKeyPromptService.prompt(request());
      expect(response.accepted, isFalse);
      expect(response.replaceExisting, isFalse);
      expect(response.errorMessage, '当前没有可用的主机密钥确认界面');
    });

    test('已注册 handler 时按正常结果返回', () async {
      SshHostKeyPromptService.setHandler((req) async {
        expect(req.id, 'wp4-test-1');
        return const SshHostKeyPromptResponse.accept();
      });
      final response = await SshHostKeyPromptService.prompt(request());
      expect(response.accepted, isTrue);
      expect(response.errorMessage, isNull);
    });
  });

  group('main.dart 启动顺序回归（源码级断言）', () {
    test('SSH handler 先于 runApp 与 McpManager.init 注册', () {
      final source = File('lib/main.dart').readAsStringSync();
      final setHandler = source.indexOf('SshHostKeyPromptService.setHandler(');
      final runAppApp = source.indexOf('runApp(const ProviderScope(');
      final mcpInit =
          source.indexOf('unawaited(McpManager.instance.init())');
      expect(setHandler, greaterThan(0));
      expect(runAppApp, greaterThan(0));
      expect(mcpInit, greaterThan(0));
      expect(setHandler, lessThan(runAppApp));
      expect(runAppApp, lessThan(mcpInit));
    });

    test('七个非关键启动阶段都经过 runStartupStages 隔离', () {
      final source = File('lib/main.dart').readAsStringSync();
      for (final id in const [
        'DbInit.reloadCaches',
        'BuiltinRunbooks.initBuiltin',
        'CredentialsStore.init',
        'ProviderConfigService.init',
        'AIEndpointsMigration.migrateIfNeeded',
        'ChangeWindowService.load',
        'NotificationService.load',
      ]) {
        expect(source, contains("id: '$id'"), reason: id);
      }
      expect(source, contains('本地数据加载失败，部分数据可能未显示'));
      expect(source, contains('runStartupStages('));
    });
  });
  group('MCP 设置保存界面拦截非回环明文 http', () {
    testWidgets('McpServerEditorDialog 保存时显示 HTTPS 提示且不保存', (tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const McpServerEditorDialog(
                  isNew: true,
                  initial: McpServerConfig(
                    id: 'wp4-test',
                    name: 'WP4 Test',
                    url: 'http://192.168.1.2:8080/mcp',
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存'));
      await tester.pump();

      expect(find.textContaining('HTTPS'), findsOneWidget);
      // 校验失败后对话框保持打开，未保存弹出。
      expect(find.text('添加 MCP 服务器'), findsOneWidget);
    });
  });
}
