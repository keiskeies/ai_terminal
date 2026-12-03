/// 统一 diff（unified diff）生成器
///
/// 用途：变更计划卡在执行前展示“逐文件改了什么”。
/// 约束：
/// - 只在文件较小时做精确 LCS；超过上限降级为“整体删除/新增”，
///   避免在 UI 线程做不可控的 O(n*m) 计算；
/// - 输出截断到 [maxChars]，截断时明确标注，不能假装完整。
class UnifiedDiffResult {
  final String text;
  final int additions;
  final int deletions;
  final bool truncated;

  const UnifiedDiffResult({
    required this.text,
    required this.additions,
    required this.deletions,
    this.truncated = false,
  });

  bool get isEmpty => text.trim().isEmpty && additions == 0 && deletions == 0;
}

class UnifiedDiff {
  /// 单边最大行数（超过则不做精确 diff）
  static const int maxLines = 800;

  /// 输出最大字符数
  static const int maxChars = 16000;

  /// 上下文行数
  static const int contextLines = 3;

  static UnifiedDiffResult build(
    String oldText,
    String newText, {
    String path = '',
    int maxOutputChars = maxChars,
  }) {
    final oldLines = _lines(oldText);
    final newLines = _lines(newText);

    if (oldLines.length > maxLines || newLines.length > maxLines) {
      return _fallback(oldLines, newLines, path, maxOutputChars);
    }

    final ops = _editScript(oldLines, newLines);
    var additions = 0;
    var deletions = 0;
    for (final op in ops) {
      if (op.kind == _OpKind.add) additions++;
      if (op.kind == _OpKind.remove) deletions++;
    }
    if (additions == 0 && deletions == 0) {
      return UnifiedDiffResult(
        text: path.isEmpty ? '' : '--- $path\n+++ $path\n',
        additions: 0,
        deletions: 0,
      );
    }

    final buf = StringBuffer();
    if (path.isNotEmpty) {
      buf.writeln('--- $path');
      buf.writeln('+++ $path');
    }
    buf.write(_hunks(ops));
    var text = buf.toString();
    var truncated = false;
    if (text.length > maxOutputChars) {
      text = '${text.substring(0, maxOutputChars)}\n'
          '… diff 已截断（超过 $maxOutputChars 字符）';
      truncated = true;
    }
    return UnifiedDiffResult(
      text: text,
      additions: additions,
      deletions: deletions,
      truncated: truncated,
    );
  }

  static List<String> _lines(String text) {
    final normalized = text.replaceAll('\r\n', '\n');
    if (normalized.isEmpty) return const [];
    final lines = normalized.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    return lines;
  }

  static UnifiedDiffResult _fallback(
    List<String> oldLines,
    List<String> newLines,
    String path,
    int maxOutputChars,
  ) {
    final buf = StringBuffer();
    if (path.isNotEmpty) {
      buf.writeln('--- $path');
      buf.writeln('+++ $path');
    }
    buf.writeln('@@ -1,${oldLines.length} +1,${newLines.length} @@');
    for (final line in oldLines) {
      buf.writeln('-$line');
    }
    for (final line in newLines) {
      buf.writeln('+$line');
    }
    var text = buf.toString();
    var truncated = false;
    if (text.length > maxOutputChars) {
      text = '${text.substring(0, maxOutputChars)}\n'
          '… diff 已截断（文件过大，仅显示部分内容）';
      truncated = true;
    }
    return UnifiedDiffResult(
      text: text,
      additions: newLines.length,
      deletions: oldLines.length,
      truncated: truncated,
    );
  }

  static List<_Op> _editScript(List<String> a, List<String> b) {
    final n = a.length;
    final m = b.length;
    // dp[i][j] = a[0..i) 与 b[0..j) 的 LCS 长度
    final dp = List<List<int>>.generate(
      n + 1,
      (_) => List<int>.filled(m + 1, 0),
      growable: false,
    );
    for (var i = 1; i <= n; i++) {
      for (var j = 1; j <= m; j++) {
        if (a[i - 1] == b[j - 1]) {
          dp[i][j] = dp[i - 1][j - 1] + 1;
        } else {
          dp[i][j] = dp[i - 1][j] >= dp[i][j - 1]
              ? dp[i - 1][j]
              : dp[i][j - 1];
        }
      }
    }
    final reversed = <_Op>[];
    var i = n;
    var j = m;
    while (i > 0 && j > 0) {
      if (a[i - 1] == b[j - 1]) {
        reversed.add(_Op(_OpKind.equal, a[i - 1]));
        i--;
        j--;
      } else if (dp[i - 1][j] >= dp[i][j - 1]) {
        reversed.add(_Op(_OpKind.remove, a[i - 1]));
        i--;
      } else {
        reversed.add(_Op(_OpKind.add, b[j - 1]));
        j--;
      }
    }
    while (i > 0) {
      reversed.add(_Op(_OpKind.remove, a[--i]));
    }
    while (j > 0) {
      reversed.add(_Op(_OpKind.add, b[--j]));
    }
    return reversed.reversed.toList(growable: false);
  }

  static String _hunks(List<_Op> ops) {
    // 找出所有变更位置，按 context 合并成 hunk
    final changed = <int>[];
    for (var i = 0; i < ops.length; i++) {
      if (ops[i].kind != _OpKind.equal) changed.add(i);
    }
    if (changed.isEmpty) return '';
    final ranges = <List<int>>[];
    var start = (changed.first - contextLines).clamp(0, ops.length - 1);
    var end = (changed.first + contextLines).clamp(0, ops.length - 1);
    for (var k = 1; k < changed.length; k++) {
      final idx = changed[k];
      final nextStart = (idx - contextLines).clamp(0, ops.length - 1);
      if (nextStart <= end + 1) {
        end = (idx + contextLines).clamp(0, ops.length - 1);
      } else {
        ranges.add([start, end]);
        start = nextStart;
        end = (idx + contextLines).clamp(0, ops.length - 1);
      }
    }
    ranges.add([start, end]);

    final buf = StringBuffer();
    for (final range in ranges) {
      var oldStart = 1;
      var newStart = 1;
      for (var i = 0; i < range[0]; i++) {
        if (ops[i].kind != _OpKind.add) oldStart++;
        if (ops[i].kind != _OpKind.remove) newStart++;
      }
      var oldCount = 0;
      var newCount = 0;
      for (var i = range[0]; i <= range[1]; i++) {
        if (ops[i].kind != _OpKind.add) oldCount++;
        if (ops[i].kind != _OpKind.remove) newCount++;
      }
      buf.writeln('@@ -$oldStart,$oldCount +$newStart,$newCount @@');
      for (var i = range[0]; i <= range[1]; i++) {
        final op = ops[i];
        final prefix = switch (op.kind) {
          _OpKind.equal => ' ',
          _OpKind.add => '+',
          _OpKind.remove => '-',
        };
        buf.writeln('$prefix${op.text}');
      }
    }
    return buf.toString();
  }
}

enum _OpKind { equal, add, remove }

class _Op {
  final _OpKind kind;
  final String text;
  const _Op(this.kind, this.text);
}
