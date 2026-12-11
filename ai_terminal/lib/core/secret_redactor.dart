import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 凭据脱敏器（安全审查 P3）
///
/// 审计日志与执行追踪会把 AI 生成的命令原样落盘。命令里可能带
/// `mysql -p<口令>`、`curl -H "Authorization: Bearer ..."`、
/// `export AWS_SECRET_ACCESS_KEY=...` 这类内容，一旦写成明文，本应只存在于
/// 会话内存的密钥就被复制到了可长期读取的普通数据表/文本文件里。
///
/// 设计取舍：**宁可过度脱敏**。误伤只损失可读性，漏一个就是凭据泄漏。
/// 所有规则都保持「键名与结构、只替换值」，让审计仍能看出用了哪个参数。
class SecretRedactor {
  const SecretRedactor._();

  static const String mask = '***';

  /// PEM 私钥整块。必须最先处理：它跨行，后续单行规则管不了。
  static final RegExp _pemBlock = RegExp(
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----',
  );

  static final List<({RegExp pattern, String Function(Match m) rewrite})>
      _rules = [
    // 1) KEY=VALUE / key: value（env、ini、yaml、--flag=value）
    (
      pattern: RegExp(
        r'\b([A-Za-z0-9_]*'
        r'(?:PASSWORD|PASSWD|PASSPHRASE|SECRET|TOKEN|API_?KEY|ACCESS_?KEY'
        r'|SECRET_?KEY|PRIVATE_?KEY|CREDENTIAL|SESSION|COOKIE|SIGNATURE'
        r'|SIG|PASS)'
        r'[A-Za-z0-9_]*)'
        r'\s*([:=])\s*'
        // 值止于空白/引号/逗号分号/& —— 排除 `&` 才能保住
        // `?token=xxx&page=2` 里后面的普通参数
        r'("[^"]*"|\x27[^\x27]*\x27|[^\s",&;]+)',
        caseSensitive: false,
      ),
      rewrite: (m) => '${m[1]}${m[2]}$mask',
    ),

    // 2) -p<紧贴值>：mysql -uroot -pS3cret / sshpass -p...
    (
      pattern: RegExp(r'''(^|[\s;|&(])-p([^\s"']{3,})'''),
      rewrite: (m) => '${m[1]}-p$mask',
    ),

    // 3) 长选项：--password xxx / --password=xxx / --api-key=xxx
    (
      pattern: RegExp(
        r'(--?(?:password|passwd|passphrase|token|secret|api-key|access-key'
        r'|secret-key|private-key|auth))(\s*[=\s]\s*)'
        r'''("[^"]*"|'[^']*'|\S+)''',
        caseSensitive: false,
      ),
      rewrite: (m) => '${m[1]}=$mask',
    ),

    // 4) HTTP 头整行取值：Authorization / X-Api-Key / Cookie
    //    值要吃到引号或行尾，否则 "Bearer xxx" 只会替换掉 "Bearer"，
    //    把真正的 token 留在明文里。
    (
      pattern: RegExp(
        r'''((?:proxy-)?authorization\s*:\s*|x-api-key\s*:\s*|api-key\s*:\s*|cookie\s*:\s*)([^"'\r\n]+)''',
        caseSensitive: false,
      ),
      rewrite: (m) => '${m[1]}$mask',
    ),

    // 5) 裸 token 字面量：Bearer eyJ... / Basic dXNl...
    (
      pattern: RegExp(r'\b(Bearer|Basic|Token)\s+([A-Za-z0-9\-._~+/=]{8,})'),
      rewrite: (m) => '${m[1]} $mask',
    ),

    // 6) URL 内嵌凭据：https://user:pass@host
    (
      pattern: RegExp(r'([A-Za-z][A-Za-z0-9+.-]*://)([^/\s:@]+):([^/\s@]+)@'),
      rewrite: (m) => '${m[1]}${m[2]}:$mask@',
    ),

    // 7) URL query 凭据：?token=xxx&sig=xxx
    (
      pattern: RegExp(
        r'([?&](?:token|access_token|refresh_token|api_key|apikey|secret'
        r'|signature|sig|password|passwd)=)[^&\s]+',
        caseSensitive: false,
      ),
      rewrite: (m) => '${m[1]}$mask',
    ),

    // 8) JWT 字面量（三段 base64url）
    (
      pattern: RegExp(
        r'\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}',
      ),
      rewrite: (_) => mask,
    ),
  ];

  /// 私钥头部标记（不要求成对）。
  ///
  /// 依据：截断、复制漏尾、或命令里只贴了密钥开头，都会得到"头 + base64
  /// 残片"。这类残片对 [_pemBlock]（要求 BEGIN/END 成对）不可见，但仍是
  /// 密钥材料的一部分。标签用 `[A-Z0-9 ]*` 而不是 [_pemBlock] 的 `[A-Z ]*`：
  /// PGP 的 `BEGIN PGP PRIVATE KEY BLOCK` 带数字，同样得被认出来。
  static final RegExp _pemHeader =
      RegExp(r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----');

  /// 文本中是否出现私钥标记——**完整块或残片都算**。
  ///
  /// 这是"该写入目标一旦含密钥就整条拒绝"的唯一判据（记忆正文、主机草案
  /// 与模板的各字段）。之所以是拒绝而不是脱敏：占位符留在记忆里会让模型
  /// 以为那里真有密钥。审计/日志一侧不在此列——那些通道必须落盘，走
  /// [redact] 的占位符替换。
  static bool containsKeyMaterial(String input) =>
      input.isNotEmpty && _pemHeader.hasMatch(input);

  /// 脱敏任意文本（命令、参数、错误消息、日志行）。
  ///
  /// 幂等：对已脱敏文本重复调用结果不变，因此可以安全地用于
  /// "启动时清洗存量数据"。
  static String redact(String input) {
    if (input.isEmpty) return input;
    var s = input.replaceAll(_pemBlock, '<私钥已脱敏>');
    for (final rule in _rules) {
      s = s.replaceAllMapped(rule.pattern, rule.rewrite);
    }
    return s;
  }

  // ════════════════════════════════════════════════════════════════
  // 输出侧：敏感命令的整段输出不落盘
  // ════════════════════════════════════════════════════════════════

  /// 判断这条命令的输出是否属于「整段都不能留」。
  ///
  /// 注意：必须传入**原始命令**，要在 redact 之前判定 —— 键名被替换后
  /// 就判不出是不是 `cat ~/.aws/credentials` 了。
  static bool isSensitiveOutputCommand(String command) {
    final c = command;

    // 直接倾倒环境/历史：一行就是一个凭据
    if (RegExp(r'\b(env|printenv|export\s+-p|history|set)\b').hasMatch(c)) {
      return true;
    }

    // 读取敏感文件：内容本身就是凭据
    final reads = RegExp(
      r'\b(cat|head|tail|less|more|grep|awk|sed|strings|xxd|base64|scp|rsync)\b',
    );
    final secretFiles = RegExp(
      r'(id_rsa|id_ed25519|id_ecdsa|id_dsa|\.aws/credentials|\.netrc|\.pgpass'
      r'|/etc/shadow|/etc/gshadow|\.kube/config|\.docker/config\.json'
      r'|\.npmrc|\.git-credentials|\.pypirc|\.htpasswd|\.env(\s|$)'
      r'|\.pem|\.p12|\.pfx)',
    );
    if (reads.hasMatch(c) && secretFiles.hasMatch(c)) return true;

    // 云 / 容器 / 密钥管理器的凭据查询
    if (RegExp(
      r'\b(kubectl\s+get\s+secrets?|docker\s+inspect|aws\s+configure'
      r'|aws\s+sts|gcloud\s+auth|vault\s+read|git\s+config\s+--list)',
    ).hasMatch(c)) {
      return true;
    }

    return false;
  }

  /// 输出侧脱敏占位符前缀。用于幂等判定，见 [redactOutput]。
  static const String suppressedPrefix = '<敏感命令输出已省略';

  /// 输出侧脱敏。命中敏感命令时只留「长度 + 内容指纹」。
  ///
  /// 为什么不留「前 N 行」：`.aws/credentials` 的第二行就是 access key，
  /// `env` 的前几行也可能直接是密钥。留任何片段都可能是泄漏。
  /// 留 sha256 前 8 位是为了让审计仍能做"是不是同一条输出"的比对。
  ///
  /// **必须幂等**：启动时的存量清洗会对同一行反复调用。缺少下面的
  /// 短路判断时，占位符会被当成原始输出再摘要一次，结果是
  /// "字符数"变成占位符自身的长度、"sha256" 每次都不同 —— 既永久丢失
  /// 原始长度与指纹，又让清洗每次启动都判定"有变化"而重写全表。
  static String redactOutput(String command, String output) {
    if (isSensitiveOutputCommand(command)) {
      if (output.startsWith(suppressedPrefix)) return output;
      final digest = sha256.convert(utf8.encode(output)).toString();
      return '$suppressedPrefix · ${output.length} 字符 · '
          'sha256:${digest.substring(0, 8)}>';
    }
    return redact(output);
  }
}
