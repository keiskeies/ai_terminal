/// 启动阶段隔离执行器。
///
/// 关键引导（主密钥、数据库）仍由 main 的 try/catch 单独处理并进入失败页；
/// 这里的阶段都是非关键初始化：任一阶段失败只收集一条用户可见警告并记录，
/// 不得让整个应用停在白屏。
library;

/// 单个非关键启动阶段。
class StartupStage {
  const StartupStage({
    required this.id,
    required this.warning,
    required this.run,
  });

  /// 日志/崩溃上报用标识（如 `DbInit.reloadCaches`）。
  final String id;

  /// 失败后展示给用户的简短提示。
  final String warning;

  /// 该阶段的实际初始化逻辑。
  final Future<void> Function() run;
}

/// 依次执行 [stages]，把每个失败隔离为 [StartupStage.warning]。
///
/// 一个阶段抛错不会中断后续阶段；每个失败都会调用 [onError]（若提供）。
/// 返回去重后的警告文案列表；全部成功时为空。
Future<List<String>> runStartupStages(
  List<StartupStage> stages, {
  void Function(Object error, StackTrace stackTrace, StartupStage stage)?
      onError,
}) async {
  final warnings = <String>[];
  for (final stage in stages) {
    try {
      await stage.run();
    } catch (error, stackTrace) {
      if (!warnings.contains(stage.warning)) warnings.add(stage.warning);
      try {
        onError?.call(error, stackTrace, stage);
      } catch (_) {
        // 错误上报本身不能阻断后续启动阶段。
      }
    }
  }
  return warnings;
}
