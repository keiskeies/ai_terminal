import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/constants.dart';
import '../core/database_startup_exception.dart';
import '../core/theme.dart';
import '../core/theme_colors.dart';

// 启动失败页不依赖 Provider/Router，只借用 v4 主题与 token。
const double _kPageMaxWidth = 640;
const double _kPagePadding = 24;
const double _kLockIconSize = 40;
const double _kDiagRadius = rCard;
const TextStyle _kTitleStyle =
    TextStyle(fontSize: 22, fontWeight: FontWeight.w600, height: 1.2);
const TextStyle _kBodyStyle = TextStyle(height: 1.5);
const TextStyle _kDiagStyle = TextStyle(
  fontSize: fSmall,
  fontFamily: kMonoFontFamily,
  fontFamilyFallback: kMonoFontFallback,
);

/// 数据库无法解锁时的阻塞界面。
///
/// 这里不能初始化正常 Provider/Router：DbInit 尚未完成，任何 DAO 读取都会
/// 触发未初始化断言。界面只提供诊断和退出，避免把“空库”当成正常状态继续跑。
class DatabaseStartupFailureApp extends StatelessWidget {
  const DatabaseStartupFailureApp({
    super.key,
    required this.error,
    this.stackTrace,
  });

  final Object error;
  final StackTrace? stackTrace;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      home: DatabaseStartupFailurePage(error: error, stackTrace: stackTrace),
    );
  }
}

class DatabaseStartupFailurePage extends StatelessWidget {
  const DatabaseStartupFailurePage({
    super.key,
    required this.error,
    this.stackTrace,
  });

  final Object error;
  final StackTrace? stackTrace;

  /// 按失败类型给出可执行的下一步（不改变任何数据）。
  String get _hint {
    final error = this.error;
    if (error is DatabaseStartupException) {
      switch (error.kind) {
        case DatabaseStartupFailureKind.masterKeyUnavailable:
          return '系统安全存储（Windows DPAPI / macOS Keychain / Linux libsecret）'
              '中的主密钥不可用。请确认当前系统用户可访问安全存储后重启；'
              '应用不会生成新密钥或新建空库。';
        case DatabaseStartupFailureKind.keyInvalid:
          return '当前主密钥无法解开已有数据库（库文件或密钥可能已变更）。'
              '原库与 WAL/SHM 已原样保留，未归档、未新建空库。'
              '请先备份应用私有目录，再通过显式恢复入口处理。';
        case DatabaseStartupFailureKind.migrationFailed:
          return '主密钥校验通过，但数据库 schema 升级失败。原库与 WAL/SHM '
              '已原样保留，请备份后重试或回退到上一版本应用。';
        case DatabaseStartupFailureKind.io:
          return '读写数据库文件失败。请检查磁盘空间与目录权限后重启。';
        case DatabaseStartupFailureKind.unknown:
          return '请复制下方诊断信息并查看 crash.log。';
      }
    }
    return '请复制下方诊断信息并查看 crash.log。';
  }

  String get _diagnostics {
    final buffer = StringBuffer()
      ..writeln('AiTerminal 数据库启动失败')
      ..writeln('时间: ${DateTime.now().toIso8601String()}')
      ..writeln('错误: $error');
    if (stackTrace != null) {
      buffer
        ..writeln()
        ..writeln('调用栈:')
        ..writeln(stackTrace);
    }
    return buffer.toString();
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Scaffold(
      backgroundColor: tc.bg,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kPageMaxWidth),
          child: Padding(
            padding: const EdgeInsets.all(_kPagePadding),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.lock_outline, size: _kLockIconSize, color: tc.warn),
                const SizedBox(height: 16),
                Text(
                  '无法解锁本地数据库',
                  style: _kTitleStyle.copyWith(color: tc.textMain),
                ),
                const SizedBox(height: 8),
                Text(
                  '为避免覆盖或丢弃已有数据，应用已停止进入主界面，也不会自动创建空库。'
                  '请确认系统安全存储中的数据库密钥可用，或恢复应用私有目录中的迁移备份后重启。',
                  style: _kBodyStyle.copyWith(color: tc.textSub),
                ),
                const SizedBox(height: 12),
                Text(
                  _hint,
                  style: _kBodyStyle.copyWith(color: tc.warn),
                ),
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(pCompact),
                  decoration: BoxDecoration(
                    color: tc.card,
                    borderRadius: BorderRadius.circular(_kDiagRadius),
                    border: Border.all(color: tc.border),
                  ),
                  child: SelectableText(
                    error.toString(),
                    style: _kDiagStyle.copyWith(color: tc.error),
                  ),
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    FilledButton.icon(
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: _diagnostics),
                        );
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('诊断信息已复制')),
                          );
                        }
                      },
                      style: FilledButton.styleFrom(
                        backgroundColor: tc.run,
                        foregroundColor: tc.onAccent,
                      ),
                      icon: const Icon(Icons.copy_all_outlined, size: 18),
                      label: const Text('复制诊断信息'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => SystemNavigator.pop(),
                      icon: const Icon(Icons.exit_to_app, size: 18),
                      label: const Text('退出应用'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}