import 'package:dio/dio.dart';

/// Web 平台无法使用 dart:io 代理；直接返回普通 Dio
Dio createSearchDio({
  required Duration timeout,
  String? proxy,
  Map<String, String>? headers,
}) {
  return Dio(BaseOptions(
    connectTimeout: timeout,
    receiveTimeout: timeout,
    headers: headers,
  ));
}

/// Web 平台无法做 DNS 解析，返回空列表（调用方按"无法校验"处理）
Future<List<String>> resolveHostIps(String host) async => const <String>[];
