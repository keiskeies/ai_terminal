/// `{{var}}` 占位符的**唯一**一份匹配与替换实现。
///
/// 为什么要有这个文件：runbook 与 command snippet 各自抄过一遍
/// `RegExp(r'\{\{(\w+)\}\}')` + 按 key `replaceAll` 的组合，两个 bug 都是抄
/// 出来的：
/// 1. `\w+` 认不出 `{{host name}}`、`{{db.host}}` 这类笔误 —— 它既不进变量
///    列表（不要求填写），`replaceAll` 又换不掉它，字面量原样进 shell；
/// 2. 变量名一旦在"列出"与"替换"两处口径不同（例如一边 trim 一边不 trim），
///    就会出现"判定为已填、实际没替换"，同样是静默执行带花括号的命令。
/// 列出/校验/替换必须共用同一套匹配规则，所以收成一个函数对，而不是让两个
/// 模型各自维护"看起来一样"的正则。
class TemplateVars {
  const TemplateVars._();

  /// 两个花括号之间的任何非花括号内容。空内容（`{{}}`，JSON 片段里常见）
  /// 不算变量：把它当成"待填变量"会让贴 JSON 的模板永远执行不了。
  static final RegExp _pattern = RegExp(r'\{\{([^{}]*)\}\}');

  /// 模板里出现的全部变量名（按首次出现顺序去重，两端空白已去掉）。
  ///
  /// 写法不规范的名字（带空格、点号）也照样列出来 —— 让用户被迫填一次、
  /// 于是发现笔误，远好过静默把 `{{host name}}` 交给 shell。
  static List<String> namesOf(String template) {
    return <String>{
      for (final m in _pattern.allMatches(template))
        if ((m.group(1) ?? '').trim().isNotEmpty) m.group(1)!.trim(),
    }.toList();
  }

  /// 哪些变量没填（缺 key 或值为空白都算没填）。
  ///
  /// 单独暴露是为了让"报错"和"判定"用同一份集合：调用方普遍要列出缺哪些，
  /// 自己再抄一遍判据（漏掉 trim）就会出现"说有变量未填、列出来却是空"的
  /// 自相矛盾提示。
  static List<String> unfilledOf(
      String template, Map<String, String> values) {
    return [
      for (final v in namesOf(template))
        if ((values[v] ?? '').trim().isEmpty) v,
    ];
  }

  /// 是否有变量没填（缺 key 或值为空白都算没填）。
  static bool hasUnfilled(String template, Map<String, String> values) =>
      unfilledOf(template, values).isNotEmpty;

  /// 按 [namesOf] 的同一套匹配替换。
  ///
  /// 未提供、或值是纯空白的占位符**原样保留**，不替换成空串：`rm -rf {{dir}}`
  /// 静默变成 `rm -rf` 比执行失败危险得多；留下花括号至少肉眼能看出没填。
  /// "空白算不算没填"必须与 [hasUnfilled] 同判据 —— 调用方普遍是"先
  /// hasUnfilled 再 resolve"，两处判据一旦不同，校验放行的命令就会在替换时
  /// 被悄悄缩短（而校验那句"变量未填"的提示也就成了假警报）。
  static String resolve(String template, Map<String, String> values) {
    final matches = _pattern.allMatches(template).toList(growable: false);
    if (matches.isEmpty) return template;
    final buf = StringBuffer();
    var cursor = 0;
    for (final m in matches) {
      buf.write(template.substring(cursor, m.start));
      final name = (m.group(1) ?? '').trim();
      final value = name.isEmpty ? null : values[name];
      buf.write(value != null && value.trim().isNotEmpty
          ? value
          : m.group(0));
      cursor = m.end;
    }
    buf.write(template.substring(cursor));
    return buf.toString();
  }
}
