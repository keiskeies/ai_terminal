import 'package:dio/dio.dart';
import 'web_search_http_stub.dart'
    if (dart.library.io) 'web_search_http_io.dart' as impl;

/// 创建搜索用 Dio
///
/// 代理只在这里注入，保证它只影响搜索后端与 fetch_url，不影响 AI/SSH 请求。
Dio createSearchDio({
  required Duration timeout,
  String? proxy,
  Map<String, String>? headers,
}) {
  return impl.createSearchDio(
    timeout: timeout,
    proxy: proxy,
    headers: headers,
  );
}

/// 解析主机名的全部 IP，供 `fetch_url` 做 SSRF 段校验。
///
/// Web 平台无法做 DNS 解析，实现返回空列表（由调用方决定如何处理）。
Future<List<String>> resolveHostIps(String host) => impl.resolveHostIps(host);
