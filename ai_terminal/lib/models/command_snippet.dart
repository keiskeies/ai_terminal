import '../utils/template_vars.dart';

class CommandSnippet {
  late String id;

  late String name;

  late String command;

  String? description;

  List<String> variables = [];

  late DateTime createdAt;

  CommandSnippet();

  CommandSnippet.create({
    required this.id,
    required this.name,
    required this.command,
    this.description,
    List<String>? variables,
  })  : variables = variables ?? [],
        createdAt = DateTime.now();

  /// 替换变量后的命令（未填的占位符原样保留，见 [TemplateVars.resolve]）
  String resolveCommand(Map<String, String> values) =>
      TemplateVars.resolve(command, values);

  /// 检查是否有未填充的变量
  bool hasUnfilledVariables(Map<String, String> values) =>
      TemplateVars.hasUnfilled(command, values);

  /// 获取所有变量名（与替换同一套匹配口径，见 [TemplateVars]）
  List<String> getAllVariables() => TemplateVars.namesOf(command);
}
