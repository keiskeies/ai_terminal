import 'dart:async';
import 'dart:convert' show utf8;
import 'package:dio/dio.dart';
import 'agent_tool.dart';
import 'command_executor.dart';
import 'web_search_config.dart';
import 'web_search_http.dart';
import 'web_search_service.dart';
import '../core/ui_text.dart';
import '../core/url_guard.dart';
import '../utils/tool_args_parser.dart';
import '../core/l10n_holder.dart';

/// 联网搜索工具
///
/// 让 AI 在自身知识不足时主动发起网络搜索，获取最新信息。
/// 与 [FetchUrlTool] 配合形成"搜索 → 精读"闭环：本工具只返回标题/URL/摘要列表，
/// AI 觉得需要详细内容时再调 fetch_url 抓正文。
///
/// 不接受 [executor] 参数（不通过 SSH/PTY 执行）；executor 字段被忽略。
///
/// ReAct 循环冲突处理：
/// - [cancelToken] 桥接到 Dio.CancelToken，使 cancelTask 能立即中断网络请求
/// - 失败时返回 [ToolResult.failure] 并附明确原因（如配额耗尽、key 失效），
///   让 AI 知道何时该停止重试，避免与 _noCommandRetryCount 配合不当导致死循环
class WebSearchTool extends AgentTool {
  @override
  String get name => 'web_search';

  @override
  ToolKind get kind => ToolKind.network;

  @override
  String get description => '联网搜索最新信息（当你的训练数据可能过时、'
      '或遇到不熟悉的概念/错误/版本号/软件包时使用）。会并发查询多个已启用后端，'
      '按 URL 去重合并后返回标题+URL+摘要列表，若需详细内容请配合 fetch_url 工具。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  query: 搜索关键词（必填）\n'
      '  max_results: 返回结果数（可选，默认 5，上限 20）';

  @override
  Map<String, dynamic>? toJsonSchema() {
    return {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description': '搜索关键词',
        },
        'max_results': {
          'type': 'integer',
          'description': '返回结果数（默认 5）',
        },
      },
      'required': ['query'],
    };
  }

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final query = args.getString('query').trim();
    final maxResults = args.getInt('max_results', defaultValue: 0);

    if (query.isEmpty) {
      return ToolResult.failure(UiText.t('参数缺失: query 为必填项', 'Missing parameter: query is required'));
    }

    onProgress?.call(L10n.str.ut_e230a6d105(query));

    // 桥接 AgentTool.cancelToken (Completer<void>) → Dio.CancelToken
    // 设计意图：cancelTask 完成 Completer 时，立即取消进行中的网络请求，
    // 否则已取消的任务仍会等待 HTTP 响应，浪费资源且可能写入已 null 的回调。
    final dioCancel = CancelToken();
    StreamSubscription<void>? sub;
    final ct = cancelToken;
    // 如果任务在工具执行前已被取消，直接返回，不浪费 API 配额
    if (ct != null && ct.isCompleted) {
      return ToolResult.failure('搜索已被取消', output: '');
    }
    if (ct != null && !ct.isCompleted) {
      sub = ct.future.asStream().listen((_) {
        if (!dioCancel.isCancelled) {
          dioCancel.cancel('task cancelled');
        }
      });
    }

    try {
      final response = await WebSearchService.instance.search(
        query,
        maxResults: maxResults > 0 ? maxResults : null,
        dioCancelToken: dioCancel,
      );
      final results = response.results;
      if (results.isEmpty) {
        final failed = response.failures
            .map((r) => '${r.provider.displayName}(${r.error})')
            .join('、');
        return ToolResult.success(
          '搜索完成，但未找到匹配结果（已尝试 ${response.reports.length} 个后端'
          '${failed.isEmpty ? '' : '；失败/跳过: $failed'}）。建议调整关键词后重试。',
        );
      }
      final buffer = StringBuffer();
      buffer.writeln(
        '聚合 ${response.successCount}/${response.reports.length} 个后端，'
        '去重后 ${results.length} 条结果：',
      );
      final failures = response.failures;
      if (failures.isNotEmpty) {
        buffer.writeln(
          '失败/跳过: ${failures.map((r) => '${r.provider.displayName}(${r.error})').join('、')}',
        );
      }
      buffer.writeln();
      for (var i = 0; i < results.length; i++) {
        buffer.writeln(results[i].toDisplayString(i));
        buffer.writeln();
      }
      buffer.writeln('提示：若需要某条结果的详细内容，可用 fetch_url 工具抓取其 URL。');
      return ToolResult.success(buffer.toString().trimRight());
    } on WebSearchCancelledError {
      // 用户取消：不当作失败（避免污染 _noCommandRetryCount；取消本身就是终态）
      return ToolResult.failure('搜索已被取消', output: '');
    } on WebSearchQuotaError catch (e) {
      // 配额/key 问题：明确告知 AI 不要再试本 provider
      final hint = e.permanent
          ? '（此错误为永久性，重试本 provider 不会成功，请改用你已有的知识回答，或提示用户检查配置）'
          : '（此错误可稍后重试，但建议先用已有知识继续任务）';
      return ToolResult.failure('${e.message}$hint');
    } on WebSearchTransientError catch (e) {
      return ToolResult.failure('${e.message}（瞬时错误，可重试一次）');
    } catch (e) {
      return ToolResult.failure('搜索失败: $e');
    } finally {
      await sub?.cancel();
    }
  }
}

/// 抓取指定 URL 的正文
///
/// 与 [WebSearchTool] 配合使用：搜索返回链接列表后，AI 可选择性地抓取
/// 某条结果的正文做精读。也可独立用于 AI 已知 URL 的场景（如文档链接）。
///
/// 输出：去除 HTML 标签后的纯文本（保留段落换行）。
/// 正文长度封顶 [maxChars]（默认 20000），保留**头部**。
///
/// 注意：与 AGENTS.md R8 的"retain TAIL"惯例不同——此处保留头部，
/// 因为 URL 正文阅读场景中头部通常是最重要的内容（标题/导言/正文开头），
/// 而尾部多为页脚/评论/广告。这是 R8 的明确边界例外。
class FetchUrlTool extends AgentTool {
  /// 默认正文字符上限（R8：无界缓冲必须有 cap）
  static const int _defaultMaxChars = 20000;

  /// 仅测试用：替换内部构建的 Dio，以便用 MockAdapter 驱动重定向 /
  /// 超大响应 / 非文本响应等分支。生产代码不传（处处为 null）。
  final Dio Function()? _dioFactoryOverride;

  FetchUrlTool({Dio Function()? dioFactory})
      : _dioFactoryOverride = dioFactory;

  /// 响应体字节硬上限。字符 cap 只作用于解析后正文，
  /// 无法阻止 `ResponseType.plain` 把整个响应读进内存，因此另设字节闸门。
  static const int _maxDownloadBytes = 2 * 1024 * 1024;

  /// 单次请求超时下限（毫秒）
  /// 网页抓取通常比搜索 API 慢，取全局配置与 20s 的较大值
  static const int _minTimeoutMs = 20000;

  @override
  String get name => 'fetch_url';

  @override
  ToolKind get kind => ToolKind.network;

  @override
  String get description => '抓取指定 URL 的网页正文（纯文本格式）。'
      '配合 web_search 工具使用：搜索得到 URL 后，可调本工具读取详细内容。'
      '也可独立用于已知 URL 的文档/页面抓取。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  url: 要抓取的 URL（必填，需以 http:// 或 https:// 开头）\n'
      '  max_chars: 正文最大字符数（可选，默认 20000）';

  @override
  Map<String, dynamic>? toJsonSchema() {
    return {
      'type': 'object',
      'properties': {
        'url': {
          'type': 'string',
          'description': '要抓取的 URL',
        },
        'max_chars': {
          'type': 'integer',
          'description': '正文最大字符数（默认 20000）',
        },
      },
      'required': ['url'],
    };
  }

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final url = args.getString('url').trim();
    final maxChars = args.getInt('max_chars', defaultValue: 0);

    if (url.isEmpty) {
      return ToolResult.failure('参数缺失: url 为必填项');
    }

    // SSRF 防护（审查 P1）：协议、主机名黑名单、IP 字面量归属
    final guard = UrlGuard.check(url);
    if (!guard.allowed) {
      return ToolResult.failure('参数错误: ${guard.reason}');
    }

    final cap = maxChars > 0 ? maxChars : _defaultMaxChars;

    onProgress?.call(L10n.str.ut_8bc3df095a(url));

    final dioCancel = CancelToken();
    StreamSubscription<void>? sub;
    final ct = cancelToken;
    // 如果任务在工具执行前已被取消，直接返回，不发起无意义的网络请求
    if (ct != null && ct.isCompleted) {
      return ToolResult.failure('抓取已被取消', output: '');
    }
    if (ct != null && !ct.isCompleted) {
      sub = ct.future.asStream().listen((_) {
        if (!dioCancel.isCancelled) {
          dioCancel.cancel('task cancelled');
        }
      });
    }

    // DNS 解析后的实际 IP 也必须校验：`0x7f.1`、十进制 IP、内网 DNS 记录
    // 都不是 IP 字面量，字面校验拦不住，只能看解析结果。
    final resolvedIps = await resolveHostIps(guard.uri!.host);
    final resolvedReason = UrlGuard.checkResolvedIps(resolvedIps);
    if (resolvedReason != null) {
      await sub?.cancel();
      return ToolResult.failure(
          '拒绝抓取: 主机 ${guard.uri!.host} 解析到受限地址（$resolvedReason）');
    }

    // 超时：取全局配置与 _minTimeoutMs 的较大值；出站代理与搜索共用
    //
    // [_dioFactoryOverride] 仅测试用：重定向链、字节闸门、内容类型这些分支
    // 必须靠可控的假响应才能覆盖，否则只能靠线上碰运气。
    final Dio dio;
    if (_dioFactoryOverride != null) {
      dio = _dioFactoryOverride();
    } else {
      final config = WebSearchConfig.load();
      final timeoutMs =
          config.backendTimeoutMs.clamp(_minTimeoutMs, 120000);
      dio = createSearchDio(
        timeout: Duration(milliseconds: timeoutMs),
        proxy: config.proxy,
        headers: {
          'User-Agent':
              'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36',
          'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        },
      );
    }

    try {
      // 逐跳跟随重定向：每一跳都重新做 URL 与 DNS 校验。
      // Dio 默认自动跟 5 跳且不校验目标，首跳合法、跳转进内网即可绕过。
      var target = guard.uri!;
      Response<ResponseBody>? resp;
      var tooManyRedirects = false;

      for (var hop = 0; hop <= UrlGuard.maxRedirects; hop++) {
        resp = await dio.get<ResponseBody>(
          target.toString(),
          options: Options(
            responseType: ResponseType.stream,
            followRedirects: false,
            validateStatus: (_) => true,
          ),
          cancelToken: dioCancel,
        );

        final status = resp.statusCode ?? 0;
        final location = resp.headers.value('Location');
        final isRedirect = status >= 300 && status < 400 && location != null;
        if (!isRedirect) break;

        if (hop == UrlGuard.maxRedirects) {
          tooManyRedirects = true;
          break;
        }

        // 3xx 的响应体不再使用：立即取消订阅，避免流式连接悬空泄漏
        try {
          await resp.data?.stream
              .listen((_) {}, cancelOnError: true)
              .cancel();
        } catch (_) {
          // 取消失败不影响后续跳转
        }

        final next = target.resolve(location);
        final nextGuard = UrlGuard.check(next.toString());
        if (!nextGuard.allowed) {
          return ToolResult.failure('拒绝跟随重定向: ${nextGuard.reason}');
        }
        final nextIps = await resolveHostIps(nextGuard.uri!.host);
        final nextIpReason = UrlGuard.checkResolvedIps(nextIps);
        if (nextIpReason != null) {
          return ToolResult.failure(
              '拒绝跟随重定向: 主机 ${nextGuard.uri!.host} 解析到受限地址（$nextIpReason）');
        }
        target = nextGuard.uri!;
      }

      if (resp == null) {
        return ToolResult.failure('抓取失败: 未获得响应');
      }
      if (tooManyRedirects) {
        return ToolResult.failure(
            '重定向次数超过上限（${UrlGuard.maxRedirects} 次）：请直接提供最终地址');
      }

      final statusCode = resp.statusCode ?? 0;
      if (statusCode == 404) {
        return ToolResult.failure('URL 不存在 (HTTP 404)：请确认链接是否正确');
      }
      if (statusCode == 403) {
        return ToolResult.failure('目标站点拒绝访问 (HTTP 403)：可能需要登录或有反爬机制');
      }
      if (statusCode >= 400) {
        return ToolResult.failure('抓取失败: 目标返回 HTTP $statusCode');
      }

      final contentType =
          (resp.headers.value('Content-Type') ?? '').toLowerCase();
      if (!_isTextualContent(contentType)) {
        return ToolResult.failure(
            '拒绝抓取: 响应类型 "$contentType" 不是文本页面（仅支持 HTML/XML/JSON/纯文本）');
      }

      final body = resp.data;
      if (body == null) {
        return ToolResult.failure('抓取失败: 响应体为空');
      }

      // 字节级上限：字符 cap 只作用于解析后的正文，管不住超大响应体。
      final html = await _readBodyCapped(body, _maxDownloadBytes);
      if (html.isEmpty) {
        return ToolResult.success(UiText.t('抓取成功，但页面内容为空。', 'Fetched successfully, but the page content is empty.'));
      }

      onProgress?.call(UiText.t('解析正文...', 'Parsing article text...'));

      final title = _extractTitle(html);
      final text = _htmlToText(html);

      final buffer = StringBuffer();
      if (title.isNotEmpty) {
        buffer.writeln(L10n.str.ut_571ec497a6(title));
        buffer.writeln();
      }
      buffer.writeln('URL: $target');
      buffer.writeln();
      buffer.writeln('正文:');
      // R8: 应用 cap；保留头部（已在类文档说明偏离原因）
      if (text.length <= cap) {
        buffer.writeln(text);
      } else {
        buffer.writeln(text.substring(0, cap));
        buffer.writeln();
        buffer.writeln('...(正文已截断，共 ${text.length} 字符，仅显示前 $cap 字符)');
      }
      return ToolResult.success(buffer.toString().trimRight());
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return ToolResult.failure('抓取已被取消', output: '');
      }
      final code = e.response?.statusCode;
      if (code == 404) {
        return ToolResult.failure('URL 不存在 (HTTP 404)：请确认链接是否正确');
      }
      if (code == 403) {
        return ToolResult.failure('目标站点拒绝访问 (HTTP 403)：可能需要登录或有反爬机制');
      }
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.receiveTimeout ||
          e.type == DioExceptionType.connectionError) {
        return ToolResult.failure('网络错误：${e.message ?? e.type.name}');
      }
      return ToolResult.failure('抓取失败: ${e.message ?? e.toString()}');
    } catch (e) {
      return ToolResult.failure('抓取失败: $e');
    } finally {
      dio.close();
      await sub?.cancel();
    }
  }

  /// 只接受文本类响应；二进制/压缩包/媒体文件直接拒绝，
  /// 避免把大块二进制读进内存再当成"正文"解析。
  bool _isTextualContent(String contentType) {
    if (contentType.isEmpty) return true; // 部分站点不返回，交给后续解析判断
    return contentType.contains('text/') ||
        contentType.contains('application/json') ||
        contentType.contains('application/xml') ||
        contentType.contains('application/xhtml') ||
        contentType.contains('application/javascript');
  }

  /// 流式读取响应体，超过 [maxBytes] 立即截断并停止读取
  Future<String> _readBodyCapped(ResponseBody body, int maxBytes) async {
    final bytes = <int>[];
    var truncated = false;

    await for (final chunk in body.stream) {
      final room = maxBytes - bytes.length;
      if (room <= 0) {
        truncated = true;
        break;
      }
      if (chunk.length > room) {
        bytes.addAll(chunk.take(room));
        truncated = true;
        break;
      }
      bytes.addAll(chunk);
    }

    final text = utf8.decode(bytes, allowMalformed: true);
    if (!truncated) return text;
    return '$text\n...(响应体超过 ${maxBytes ~/ 1024} KB 上限，已截断)';
  }

  /// 提取 `<title>` 内容
  String _extractTitle(String html) {
    final m = RegExp(
      r'<title[^>]*>(.*?)</title>',
      caseSensitive: false,
      multiLine: true,
      dotAll: true,
    ).firstMatch(html);
    if (m == null) return '';
    return _decodeEntities(m.group(1) ?? '').trim();
  }

  /// HTML → 纯文本
  ///
  /// 策略：
  /// 1. 删除非正文区块（script/style/nav/head/header/footer/noscript）
  /// 2. 块级元素闭合标签后插入换行，保留段落结构
  /// 3. 删除所有剩余标签
  /// 4. 解码 HTML 实体
  /// 5. 压缩多余空白
  ///
  /// 不依赖外部 html 解析库（pubspec 无 html 依赖），粗糙但够用：
  /// AI 能从中提取有用信息即可，不需要像素级 markdown 还原。
  String _htmlToText(String html) {
    var s = html;
    // 1. 去除非正文区块
    //    注意：head 必须删除，否则 <title> 文本会混入正文且与"标题:"行重复
    //    header 是 HTML5 语义标签（页面页眉），与 head 不同，两者都要删
    s = s.replaceAll(
      RegExp(
        r'<(script|style|nav|head|header|footer|noscript|svg|iframe)[^>]*>.*?</\1>',
        caseSensitive: false,
        multiLine: true,
        dotAll: true,
      ),
      '',
    );
    // 2. 块级闭合标签转换行
    s = s.replaceAll(
      RegExp(
        r'</(p|div|section|article|li|h[1-6]|tr|br|blockquote|pre)>',
        caseSensitive: false,
      ),
      '\n',
    );
    // <br> 单标签
    s = s.replaceAll(
      RegExp(r'<br\s*/?>', caseSensitive: false),
      '\n',
    );
    // 3. 去剩余标签
    s = s.replaceAll(RegExp(r'<[^>]+>'), '');
    // 4. 解码实体
    s = _decodeEntities(s);
    // 5. 压缩 3+ 换行为 2 个，去行首尾空白
    final lines = s.split('\n').map((l) => l.trim()).toList();
    s = lines.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n');
    return s.trim();
  }

  String _decodeEntities(String s) {
    return s
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ')
        .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
          final code = int.tryParse(m.group(1) ?? '');
          return code != null ? String.fromCharCode(code) : (m.group(0) ?? '');
        })
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
          final code = int.tryParse(m.group(1) ?? '', radix: 16);
          return code != null ? String.fromCharCode(code) : (m.group(0) ?? '');
        });
  }
}
