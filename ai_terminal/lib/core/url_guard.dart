/// URL 安全守卫（SSRF 防护）
///
/// `fetch_url` 的入参完全由模型生成，而模型可能被网页内容提示注入。
/// 若不做限制，一条 `http://169.254.169.254/latest/meta-data/iam/...`
/// 就能把云主机凭证读进对话历史。这里做两件事：
///
/// 1. 字面校验：协议、主机名黑名单、IP 字面量归属
/// 2. 解析校验：DNS 解析后的实际 IP 归属（防 `0x7f.1` / 十进制 IP 之类变形）
///
/// 纯 Dart、无 dart:io 依赖，Web 端也能编译；解析部分由调用方通过
/// 条件导入提供（见 `web_search_http.dart` 的 `resolveHostIps`）。
class UrlGuardResult {
  const UrlGuardResult.allowed(Uri this.uri) : reason = null;
  const UrlGuardResult.blocked(this.reason) : uri = null;

  /// 校验通过时给出规范化后的 URI
  final Uri? uri;

  /// 拒绝原因（人类可读，会直接喂给模型）
  final String? reason;

  bool get allowed => uri != null;
}

class UrlGuard {
  const UrlGuard._();

  /// 允许跟随的重定向跳数：每一跳都重新校验，不允许"一次校验管到底"
  static const int maxRedirects = 3;

  /// 明确禁止的主机名（本机 / 容器网关 / 云元数据别名）
  static const Set<String> _blockedHosts = {
    'localhost',
    'localhost.localdomain',
    'ip6-localhost',
    'ip6-loopback',
    'metadata',
    'metadata.google.internal',
    'metadata.goog',
    'instance-data',
    'instance-data.ec2.internal',
    'host.docker.internal',
    'gateway.docker.internal',
    'docker.for.mac.host.internal',
    'docker.for.win.host.internal',
    'kubernetes.default',
    'kubernetes.default.svc',
  };

  /// 内部域名后缀：mDNS、内网域、K8s 集群域、反向解析域
  static const List<String> _blockedHostSuffixes = [
    '.localhost',
    '.local',
    '.internal',
    '.localdomain',
    '.svc',
    '.cluster.local',
    '.in-addr.arpa',
  ];

  /// 校验 URL 字面：协议 + 主机名 + IP 字面量
  static UrlGuardResult check(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return const UrlGuardResult.blocked('URL 为空');

    final uri = Uri.tryParse(trimmed);
    if (uri == null) return const UrlGuardResult.blocked('URL 格式无效');
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      final scheme = uri.scheme.isEmpty ? '(空)' : uri.scheme;
      return UrlGuardResult.blocked('仅允许 http/https，收到: $scheme');
    }

    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return const UrlGuardResult.blocked('URL 缺少主机名');

    if (_blockedHosts.contains(host)) {
      return UrlGuardResult.blocked('拒绝访问本机/内部主机: $host');
    }
    for (final suffix in _blockedHostSuffixes) {
      if (host.endsWith(suffix)) {
        return UrlGuardResult.blocked('拒绝访问内部域名: $host');
      }
    }

    // 主机名本身就是 IP 字面量时可以直接判段（IPv6 字面量形如 [::1]）
    final literalReason = blockedAddressReason(host);
    if (literalReason != null) {
      return UrlGuardResult.blocked('拒绝访问内网/保留地址 $host（$literalReason）');
    }

    return UrlGuardResult.allowed(uri);
  }

  /// 校验 DNS 解析结果。任一地址落在受限网段即拒绝。
  /// 空列表表示无法解析（调用方自行决定放行或失败）。
  static String? checkResolvedIps(List<String> ips) {
    for (final ip in ips) {
      final reason = blockedAddressReason(ip);
      if (reason != null) return reason;
    }
    return null;
  }

  /// 该地址是否落在受限网段；是则返回原因，否则 null
  static String? blockedAddressReason(String address) {
    final v4 = _parseIpv4(address);
    if (v4 != null) return _ipv4Reason(v4);
    return _ipv6Reason(address);
  }

  static List<int>? _parseIpv4(String host) {
    final parts = host.trim().split('.');
    if (parts.length != 4) return null;
    final out = <int>[];
    for (final part in parts) {
      if (part.isEmpty || part.length > 3) return null;
      // 拒绝 0x7f / 0177 这类非十进制写法，避免与 URI 解析结果不一致
      if (!RegExp(r'^\d+$').hasMatch(part)) return null;
      final value = int.tryParse(part);
      if (value == null || value < 0 || value > 255) return null;
      out.add(value);
    }
    return out;
  }

  static String? _ipv4Reason(List<int> o) {
    final a = o[0];
    final b = o[1];
    final c = o[2];
    if (a == 0) return '本网络 0.0.0.0/8';
    if (a == 10) return '私有网段 10.0.0.0/8';
    if (a == 127) return '回环地址 127.0.0.0/8';
    if (a == 169 && b == 254) return '链路本地/云元数据 169.254.0.0/16';
    if (a == 172 && b >= 16 && b <= 31) return '私有网段 172.16.0.0/12';
    if (a == 192 && b == 168) return '私有网段 192.168.0.0/16';
    if (a == 192 && b == 0 && c == 0) return '保留段 192.0.0.0/24';
    if (a == 192 && b == 0 && c == 2) return '文档示例段 192.0.2.0/24';
    if (a == 198 && (b == 18 || b == 19)) return '基准测试段 198.18.0.0/15';
    if (a == 100 && b >= 64 && b <= 127) return 'CGNAT 100.64.0.0/10';
    if (a >= 224) return '组播/保留段 224.0.0.0/3';
    return null;
  }

  static String? _ipv6Reason(String host) {
    final h = host.trim().toLowerCase();
    if (!h.contains(':')) return null;

    // IPv4 映射：::ffff:127.0.0.1
    final mapped = RegExp(r'^::ffff:(\d+\.\d+\.\d+\.\d+)$').firstMatch(h);
    if (mapped != null) {
      final v4 = _parseIpv4(mapped.group(1)!);
      if (v4 != null) {
        final reason = _ipv4Reason(v4);
        if (reason != null) return 'IPv4 映射地址（$reason）';
      }
      return null;
    }

    if (h == '::1' || h == '0:0:0:0:0:0:0:1') return '回环地址 ::1';
    if (h == '::' || h == '0:0:0:0:0:0:0:0') return '未指定地址 ::';

    final firstGroup = h.split(':').first;
    if (firstGroup.length < 2) return null;
    final value = int.tryParse(firstGroup, radix: 16);
    if (value == null) return null;

    if (value >= 0xfc00 && value <= 0xfdff) return '唯一本地地址 fc00::/7';
    if ((value & 0xffc0) == 0xfe80) return '链路本地 fe80::/10';
    if ((value & 0xff00) == 0xfe00) return '站点本地 fec0::/10';
    if ((value & 0xff00) == 0xff00) return '组播 ff00::/8';
    return null;
  }
}
