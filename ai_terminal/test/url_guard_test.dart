import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/core/url_guard.dart';

void main() {
  group('UrlGuard.check - 允许公网地址', () {
    test('普通 https 页面', () {
      final r = UrlGuard.check('https://example.com/docs');
      expect(r.allowed, isTrue);
    });

    test('普通 http 页面', () {
      final r = UrlGuard.check('http://example.com');
      expect(r.allowed, isTrue);
    });

    test('公网 IP 字面量', () {
      final r = UrlGuard.check('https://8.8.8.8/resolve');
      expect(r.allowed, isTrue);
    });

    test('172.32.x 不在 172.16/12 私网范围内', () {
      final r = UrlGuard.check('http://172.32.0.1/');
      expect(r.allowed, isTrue);
    });
  });

  group('UrlGuard.check - 拒绝内网与云元数据', () {
    test('云元数据 169.254.169.254', () {
      final r = UrlGuard.check('http://169.254.169.254/latest/meta-data/');
      expect(r.allowed, isFalse);
      expect(r.reason, contains('169.254'));
    });

    test('回环 127.0.0.1', () {
      expect(UrlGuard.check('http://127.0.0.1:8080/').allowed, isFalse);
    });

    test('localhost', () {
      expect(UrlGuard.check('http://localhost:3000/').allowed, isFalse);
    });

    test('私有网段 10.x', () {
      expect(UrlGuard.check('http://10.1.2.3/').allowed, isFalse);
    });

    test('私有网段 192.168.x', () {
      expect(UrlGuard.check('http://192.168.1.1/').allowed, isFalse);
    });

    test('私有网段 172.16.x', () {
      expect(UrlGuard.check('http://172.16.5.4/').allowed, isFalse);
    });

    test('IPv6 回环 [::1]', () {
      expect(UrlGuard.check('http://[::1]:8080/').allowed, isFalse);
    });

    test('IPv6 唯一本地 fc00::', () {
      expect(UrlGuard.check('http://[fd00::1]/').allowed, isFalse);
    });

    test('云元数据主机别名', () {
      expect(
        UrlGuard.check('http://metadata.google.internal/computeMetadata/v1/')
            .allowed,
        isFalse,
      );
    });

    test('K8s 集群内域名', () {
      expect(
        UrlGuard.check('http://kubernetes.default.svc/api').allowed,
        isFalse,
      );
    });

    test('.local 内网域名', () {
      expect(UrlGuard.check('http://nas.local/').allowed, isFalse);
    });

    test('非 http/https 协议', () {
      expect(UrlGuard.check('ftp://example.com/x').allowed, isFalse);
      expect(UrlGuard.check('file:///etc/passwd').allowed, isFalse);
    });

    test('畸形 URL', () {
      expect(UrlGuard.check('').allowed, isFalse);
    });
  });

  group('UrlGuard.checkResolvedIps - DNS 解析后的归属校验', () {
    test('解析到回环则拒绝', () {
      expect(UrlGuard.checkResolvedIps(['127.0.0.1']), isNotNull);
    });

    test('解析到内网则拒绝', () {
      expect(UrlGuard.checkResolvedIps(['93.184.216.34', '10.0.0.5']), isNotNull);
    });

    test('全公网则放行', () {
      expect(UrlGuard.checkResolvedIps(['93.184.216.34', '1.1.1.1']), isNull);
    });

    test('无法解析（空列表）不在此层拦截', () {
      expect(UrlGuard.checkResolvedIps(const []), isNull);
    });

    test('IPv4 映射的 IPv6 回环也拦', () {
      expect(UrlGuard.checkResolvedIps(['::ffff:127.0.0.1']), isNotNull);
    });
  });

  group('UrlGuard.blockedAddressReason - 网段边界', () {
    test('0.0.0.0/8', () {
      expect(UrlGuard.blockedAddressReason('0.1.2.3'), isNotNull);
    });

    test('100.64/10 CGNAT', () {
      expect(UrlGuard.blockedAddressReason('100.64.0.1'), isNotNull);
      expect(UrlGuard.blockedAddressReason('100.128.0.1'), isNull);
    });

    test('198.18/15 基准测试段', () {
      expect(UrlGuard.blockedAddressReason('198.18.0.1'), isNotNull);
      expect(UrlGuard.blockedAddressReason('198.20.0.1'), isNull);
    });

    test('组播段', () {
      expect(UrlGuard.blockedAddressReason('224.0.0.1'), isNotNull);
    });

    test('公网地址', () {
      expect(UrlGuard.blockedAddressReason('93.184.216.34'), isNull);
    });

    test('非 IP 字符串不误判', () {
      expect(UrlGuard.blockedAddressReason('example.com'), isNull);
    });
  });
}
