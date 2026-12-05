import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// 创建带 HTTP 代理的 Dio
///
/// Dart 的 [HttpClient.findProxy] 只支持 HTTP 代理（HTTPS 目标通过 CONNECT
/// 隧道），不支持 SOCKS5、HTTPS 代理或代理账号密码；设置页只接受
/// `http://host:port` 或 `host:port`。
Dio createSearchDio({
  required Duration timeout,
  String? proxy,
  Map<String, String>? headers,
}) {
  final dio = Dio(BaseOptions(
    connectTimeout: timeout,
    receiveTimeout: timeout,
    headers: headers,
  ));

  final hostPort = _parseProxy(proxy);
  if (hostPort == null) return dio;

  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = HttpClient();
      client.connectionTimeout = timeout;
      client.findProxy = (_) => 'PROXY $hostPort';
      return client;
    },
  );
  return dio;
}

String? _parseProxy(String? raw) {  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  final withScheme =
      trimmed.contains('://') ? trimmed : 'http://$trimmed';
  final uri = Uri.tryParse(withScheme);
  if (uri == null || uri.host.isEmpty) return null;
  if (uri.scheme != 'http') return null;
  if (uri.userInfo.isNotEmpty) return null;
  final port = uri.hasPort ? uri.port : 80;
  return '${uri.host}:$port';
}

/// 解析主机名的全部 IP，供 `fetch_url` 做 SSRF 网段校验。
///
/// 失败/超时返回空列表：调用方此时无法判断归属，交由请求本身失败，
/// 不会因为解析失败而放行一个内网地址（内网地址多为字面量，已在字面校验拦截）。
Future<List<String>> resolveHostIps(String host) async {
  try {
    final addresses =
        await InternetAddress.lookup(host).timeout(const Duration(seconds: 3));
    return addresses.map((a) => a.address).toList(growable: false);
  } catch (_) {
    return const <String>[];
  }
}
