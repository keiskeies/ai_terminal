// 纯 Dart 工具，无 Flutter 依赖。

/// Shell 参数引用（quoting）。
///
/// 存在的理由：代码里有 4 处手写 `'$x'` 拼 shell 命令（`ssh_service`、
/// `local_terminal_service`、`agent_tool` 的 grep pattern、`rollback_advisor`
/// 的回滚建议），全部只做了一半的事 —— 把路径塞进单引号里。一旦路径本身
/// 含空格或单引号就散架：
///
/// ```dart
/// // 反例（曾真实存在于 rollback_advisor）：
/// 'cp -a "/var/www/my site.conf.bak" "/var/www/my site.conf"'
/// // 备份路径来自目标路径，所以目标含空格时备份路径也含空格；
/// // 再加上 parseBackupPath 用 \S+ 解析，路径在第一个空格处被截断，
/// // 还原命令变成 cp -a "/var/www/my" ... —— 一条注定失败却不报错的命令。
/// ```
///
/// 这类缺陷的共同形态是"用字符串拼接表达结构化语义"，正确做法只有一种：
/// 让需要被 shell 当成**一个参数**的东西，严格按 POSIX 单引号规则包起来。
class ShellQuote {
  ShellQuote._();

  /// 可以不加引号的字符集。
  ///
  /// 保守取值：只放 POSIX 明确安全的字符。`~`、`*`、`?`、`$`、`(`、`)`、
  /// `{`、`}`、`[`、`]`、空格、引号、反斜杠、`;`、`&`、`|`、`<`、`>`、
  /// `!`、`#` 一律视为需要引用 —— 宁可多加一对引号，也不要让 shell 多解释一层。
  static final RegExp _safe = RegExp(r'^[A-Za-z0-9_@%+=:,./-]+$');

  /// 总是加单引号（供已有 `'$x'` 调用点替换，输出与它们历史行为逐字节相同）。
  ///
  /// 单引号内除 `'` 本身没有任何转义，因此 `'` 必须写成 `'\''`
  /// （闭合 → 转义的单引号 → 重新打开）。
  static String singleQuote(String raw) {
    return "'${raw.replaceAll("'", r"'\''")}'";
  }

  /// 能省则省：安全字符原样返回（保持命令可读），否则走 [singleQuote]。
  ///
  /// 空串必须返回 `''` —— 裸空串会让后续参数错位（`cp a` 少一个参数）。
  static String quote(String raw) {
    if (raw.isEmpty) return "''";
    if (_safe.hasMatch(raw)) return raw;
    return singleQuote(raw);
  }
}
