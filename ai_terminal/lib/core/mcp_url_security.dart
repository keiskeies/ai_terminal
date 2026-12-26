import 'dart:io';

import 'ui_text.dart';

/// MCP HTTP 传输地址的安全校验。
///
/// 规则：仅允许 `https`，或指向本机回环地址（localhost / 127.0.0.1 / ::1）的 `http`。
/// 非回环地址使用明文 HTTP 会暴露 MCP 凭据与工具参数，必须拒绝。
///
/// 保存配置（设置页、内联编辑表单）与建立连接（McpConnection）必须共用本
/// Helper，避免只在 UI 拦截、真正连接时仍可被绕过。
/// 注意：OAuth 的回调地址（http://127.0.0.1:&lt;port&gt;/callback）由本机回环监听，
/// 不走本校验，属合法例外。
String? mcpHttpUrlError(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      !uri.hasScheme ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return UiText.t(
      '服务器 URL 必须是 http(s) 地址',
      'Server URL must be an http(s) address',
    );
  }
  if (uri.scheme == 'http' && !isLoopbackMcpHost(uri.host)) {
    return UiText.t(
      'MCP 服务器使用明文 HTTP 时仅允许回环地址（localhost / 127.0.0.1 / ::1），其他地址必须使用 HTTPS',
      'Plain HTTP is only allowed for loopback MCP servers (localhost / 127.0.0.1 / ::1). Use HTTPS for all other hosts.',
    );
  }
  return null;
}

/// 校验并解析 MCP HTTP(S) 地址；不合法时抛出带可读文案的 [ArgumentError]。
Uri parseMcpHttpUrl(String raw) {
  final error = mcpHttpUrlError(raw);
  if (error != null) throw ArgumentError(error);
  return Uri.parse(raw.trim());
}

/// 仅当 host 是本机回环地址（localhost / 127.0.0.1 / ::1）时返回 true。
bool isLoopbackMcpHost(String host) {
  final normalized = host.toLowerCase().replaceAll(RegExp(r'\.+$'), '');
  if (normalized == 'localhost') return true;
  final address = InternetAddress.tryParse(normalized);
  return address?.isLoopback ?? false;
}
