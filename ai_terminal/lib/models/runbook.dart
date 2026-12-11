import '../core/l10n_holder.dart';
import '../utils/template_vars.dart';

/// 工作流类型
enum RunbookType {
  /// AI 执行：自然语言描述任务，AI 按 ReAct 框架执行
  agent,

  /// 直接执行：变量替换后在终端直接执行命令
  command,
}

/// 工作流分类
enum RunbookCategory {
  inspection, // 巡检
  security, // 安全
  deployment, // 部署
  troubleshooting, // 故障排查
  maintenance, // 日常维护
  custom, // 自定义
}

/// 运维工作流 — 用户可沉淀的运维操作模板
/// 支持两种类型：agent（AI 执行）和 command（直接执行）
/// 支持参数化变量 {{var}}
class Runbook {
  late String id;

  late String name;

  late String icon;

  String? description;

  late RunbookType type;

  late RunbookCategory category;

  /// 内容：agent 类型是自然语言 prompt，command 类型是 shell 命令
  late String content;

  /// 是否内置模板（内置不可删除，可克隆修改）
  bool isBuiltin = false;

  late DateTime createdAt;

  late DateTime updatedAt;

  /// 执行次数（用户可查看哪些工作流最常用）
  int runCount = 0;

  /// 最近执行时间
  DateTime? lastRunAt;

  Runbook();

  Runbook.create({
    required this.id,
    required this.name,
    required this.icon,
    required this.type,
    required this.category,
    required this.content,
    this.description,
    this.isBuiltin = false,
  })  : createdAt = DateTime.now(),
        updatedAt = DateTime.now();

  /// 内容中的所有变量名 `{{var}}`（含写法不规范的那些）。
  ///
  /// 匹配口径见 [TemplateVars]：列出、校验、替换必须共用同一套正则，否则
  /// 会出现"判定为已填、实际没替换"，字面量 `{{host name}}` 静默进 shell。
  List<String> getAllVariables() => TemplateVars.namesOf(content);

  /// 替换变量后的内容（未填的占位符原样保留，见 [TemplateVars.resolve]）
  String resolveContent(Map<String, String> values) =>
      TemplateVars.resolve(content, values);

  /// 检查是否有未填充的变量
  bool hasUnfilledVariables(Map<String, String> values) =>
      TemplateVars.hasUnfilled(content, values);

  /// 未填充的变量名（报错时要列出来，判据必须与 [hasUnfilledVariables] 同源）。
  List<String> unfilledVariables(Map<String, String> values) =>
      TemplateVars.unfilledOf(content, values);

  Runbook clone() {
    return Runbook.create(
      id: '', // 调用方分配新 id
      name: L10n.str.runbookCopy(name),
      icon: icon,
      type: type,
      category: RunbookCategory.custom,
      content: content,
      description: description,
      isBuiltin: false,
    );
  }
}
