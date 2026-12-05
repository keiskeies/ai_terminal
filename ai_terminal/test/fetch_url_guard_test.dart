import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/web_tools.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

/// fetch_url 不使用 executor（纯 HTTP），给它一个"被触达即失败"的桩。
class _ExplodingExecutor implements CommandExecutor {
  @override
  bool get isConnected => throw StateError('fetch_url 不应触达 executor');
  @override
  Stream<String> get output => throw StateError('fetch_url 不应触达 executor');
  @override
  void execute(String command) => throw StateError('fetch_url 不应触达 executor');
  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async =>
      throw StateError('fetch_url 不应触达 executor');
  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      throw StateError('fetch_url 不应触达 executor');
  @override
  Future<String> runOnce(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) async =>
      throw StateError('fetch_url 不应触达 executor');
  @override
  void writeToTerminal(String data) =>
      throw StateError('fetch_url 不应触达 executor');
}

/// 受控 Dio：按路径返回预设响应，并记录实际发出的每一跳。
class _ScriptedAdapter implements HttpClientAdapter {
  _ScriptedAdapter(this.script);

  /// path → (statusCode, headers, body)
  final Map<String, ({int status, Map<String, List<String>> headers, String body})>
      script;

  final List<String> requested = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final uri = Uri.parse(options.uri.toString());
    requested.add(uri.toString());
    final entry = script[uri.path];
    if (entry == null) {
      return ResponseBody(
        Stream.value(Uint8List.fromList(utf8.encode('no script for $uri'))),
        599,
        headers: const {},
      );
    }
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(entry.body))),
      entry.status,
      headers: entry.headers,
    );
  }

  @override
  void close({bool force = false}) {}
}

FetchUrlTool _tool(_ScriptedAdapter adapter) {
  final dio = Dio()..httpClientAdapter = adapter;
  return FetchUrlTool(dioFactory: () => dio);
}

void main() {
  group('fetch_url - SSRF 与响应闸门（P1 回归）', () {
    test('内网 IP 字面量在发请求前就被拒绝', () async {
      final adapter = _ScriptedAdapter({});
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://169.254.169.254/latest/meta-data'}),
      );
      expect(result.success, isFalse);
      expect(adapter.requested, isEmpty, reason: '被拒的 URL 不应产生出站请求');
    });

    test('重定向指向云元数据 → 拒绝，且不发出第二跳', () async {
      // 首跳合法、跳转进内网：这正是 dio 默认自动跟随时会被绕过的形态。
      final adapter = _ScriptedAdapter({
        '/start': (
          status: 302,
          headers: const {
            'location': ['http://169.254.169.254/latest/meta-data']
          },
          body: '',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/start'}),
      );
      expect(result.success, isFalse);
      final text = '${result.error ?? ''}${result.output}';
      expect(text, contains('拒绝跟随重定向'));
      expect(adapter.requested.length, 1,
          reason: '第二跳必须在校验阶段拦下，不能真的发出去');
    });

    test('重定向指向私有网段 → 拒绝', () async {
      final adapter = _ScriptedAdapter({
        '/a': (
          status: 301,
          headers: const {'location': ['http://10.0.0.1/internal']},
          body: '',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/a'}),
      );
      expect(result.success, isFalse);
      expect('${result.error ?? ''}${result.output}', contains('拒绝跟随重定向'));
    });

    test('相对 Location 能正确解析为绝对地址并跟随', () async {
      final adapter = _ScriptedAdapter({
        '/start': (
          status: 302,
          headers: const {'location': ['/next']},
          body: '',
        ),
        '/next': (
          status: 200,
          headers: const {'content-type': ['text/html; charset=utf-8']},
          body: '<html><title>Next</title><body><p>hello body</p></body></html>',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/start'}),
      );
      expect(result.success, isTrue, reason: '${result.error}');
      expect(result.output, contains('hello body'));
      expect(adapter.requested.length, 2);
      expect(adapter.requested.last, 'http://example.com/next');
    });

    test('重定向次数超过上限 → 明确报错而非死循环', () async {
      final adapter = _ScriptedAdapter({
        '/loop': (
          status: 302,
          headers: const {'location': ['/loop']},
          body: '',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/loop'}),
      );
      expect(result.success, isFalse);
      expect('${result.error ?? ''}${result.output}', contains('超过上限'));
    });

    test('超大响应体按字节上限截断（隔离字符 cap）', () async {
      // 构造：正文只有一句话，后面堆 3MB 的标签噪声。
      // 这样解析后的正文字符数远小于 20000，字符 cap 不会触发 ——
      // 若截断提示仍出现，只可能来自 2MB 的**字节**闸门。
      final noise = '<div>' * 600000; // ≈3.0MB
      final big = '<html><body>VISIBLE TEXT$noise</body></html>';
      final adapter = _ScriptedAdapter({
        '/big': (
          status: 200,
          headers: const {'content-type': ['text/html']},
          body: big,
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/big'}),
      );
      expect(result.success, isTrue, reason: '${result.error}');
      expect(result.output, contains('VISIBLE TEXT'));
      expect(result.output, contains('响应体超过'),
          reason: '必须由字节闸门截断，而不是字符 cap');
    });

    test('非文本响应类型被拒绝', () async {
      final adapter = _ScriptedAdapter({
        '/bin': (
          status: 200,
          headers: const {'content-type': ['application/octet-stream']},
          body: 'MZ...',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/bin'}),
      );
      expect(result.success, isFalse);
      expect('${result.error ?? ''}${result.output}', contains('不是文本页面'));
    });

    test('JSON 响应仍被接受（避免闸门过紧误伤 API）', () async {
      final adapter = _ScriptedAdapter({
        '/api': (
          status: 200,
          headers: const {'content-type': ['application/json']},
          body: '{"ok":true,"items":[1,2,3]}',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/api'}),
      );
      expect(result.success, isTrue, reason: '${result.error}');
      expect(result.output, contains('ok'));
    });

    test('404 给出可读错误', () async {
      final adapter = _ScriptedAdapter({
        '/missing': (
          status: 404,
          headers: const {'content-type': ['text/html']},
          body: 'not found',
        ),
      });
      final result = await _tool(adapter).execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({'url': 'http://example.com/missing'}),
      );
      expect(result.success, isFalse);
      expect('${result.error ?? ''}${result.output}', contains('404'));
    });

    test('非 http(s) 协议被拒绝', () async {
      final adapter = _ScriptedAdapter({});
      for (final url in ['file:///etc/passwd', 'ftp://x/y', 'gopher://h/1']) {
        final result = await _tool(adapter).execute(
          executor: _ExplodingExecutor(),
          args: ToolArgs({'url': url}),
        );
        expect(result.success, isFalse, reason: url);
      }
      expect(adapter.requested, isEmpty);
    });
  });
}
