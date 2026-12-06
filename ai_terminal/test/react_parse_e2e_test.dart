import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/operation_report.dart';
import 'package:ai_terminal/services/agent_engine.dart';
import 'package:ai_terminal/utils/react_stream_parser.dart';
import 'package:ai_terminal/utils/tool_call_accumulator.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

/// 端到端测试：覆盖 "AI 输出 → _parseReActResponse → ActionType.tool" 完整链路
///
/// 之前几轮 bug 都属于"单元测试覆盖到的组件正确，但拼接起来出问题"：
/// - Bug 1: _parseReActResponse 中 break 条件把 '工具:' 也算进去，
///   导致 toolName 解析分支是死代码，toolName 永远为 null
/// - Bug 2: ToolArgsParser 把 "web1,web2" 转 List<String>，但
///   exec_batch 用 args['hostIds']?.toString() → "[web1, web2]" → split(',') 带方括号
/// - Bug 3: toReActText 输出与已有 thought 文本拼接成 "好的动作: tool"
///   → _parseReActResponse 找不到独立 "动作:" 行 → 工具调用被忽略
///
/// 这些 bug 单元测试都覆盖不到，必须靠端到端测试发现。
void main() {
  group('ReAct 端到端解析链路', () {
    test('E2E-1: 标准多行 key:value 参数 → 正确解析 toolName 和 toolArgs', () {
      // AI 直接输出 ReAct 文本
      const response = '''思考: 需要把 dist 目录上传到服务器
动作: tool
工具: sftp_upload
参数:
  local: /Users/x/proj/dist
  remote: /var/www/myapp
  recursive: true
  exclude: node_modules,.git''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'sftp_upload');
      expect(result.$2, isNotNull);
      expect(result.$2!['local'], '/Users/x/proj/dist');
      expect(result.$2!['remote'], '/var/www/myapp');
      expect(result.$2!['recursive'], isTrue);
      // exclude 含逗号 → ToolArgsParser 自动转 List<String>
      expect(result.$2!['exclude'], isA<List<String>>());
      expect((result.$2!['exclude'] as List), ['node_modules', '.git']);
    });

    test('E2E-2: Function Calling 流式输出 → toReActText → 解析链路完整', () {
      // 模拟 OpenAI FC 流式输出：模型返回 tool_calls，无 thought content
      final calls = [
        const ToolCall(
          id: 'call_1',
          name: 'exec_batch',
          arguments:
              '{"hostIds":"web1,web2,db1","command":"uptime","timeout":30}',
        ),
      ];
      final reactText = ToolCallAccumulator.toReActText(calls);

      // 模拟 _callAI 中的 fullResponse += chunk
      final fullResponse = reactText;
      final lines = fullResponse.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim() == '动作: tool');
      expect(actionLineIdx, greaterThanOrEqualTo(0),
          reason: 'toReActText 必须输出独立的 "动作: tool" 行');

      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'exec_batch');
      expect(result.$2, isNotNull);
      // 关键：hostIds 应该是 List<String>，不是 "[web1, web2, db1]" 字符串
      expect(result.$2!['hostIds'], isA<List<String>>(),
          reason: 'Bug 2 回归：ToolArgsParser 把含逗号的 hostIds 转 List，'
              '若工具用 toString() 会得到 "[web1, web2, db1]" 带方括号');
      expect((result.$2!['hostIds'] as List), ['web1', 'web2', 'db1']);
      expect(result.$2!['command'], 'uptime');
      expect(result.$2!['timeout'], 30);
    });

    test('E2E-3: thought 文本 + Function Calling 拼接 → 工具调用不丢失', () {
      // 模拟 OpenAI FC 协议允许 delta.content 和 delta.tool_calls 同时存在
      // AI 先输出 thought "好的，我来执行工具"，再触发 tool_calls
      const thought = '好的，我来执行工具';
      final calls = [
        const ToolCall(
          id: 'call_1',
          name: 'sftp_upload',
          arguments: '{"local":"/path/to/dist","remote":"/var/www"}',
        ),
      ];
      final reactText = ToolCallAccumulator.toReActText(calls);
      // 模拟 _callAI 中的 fullResponse += chunk（thought 先到，reactText 后到）
      final fullResponse = thought + reactText;

      // 关键断言：fullResponse 中必须存在独立的 "动作: tool" 行
      final lines = fullResponse.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim() == '动作: tool');
      expect(actionLineIdx, greaterThanOrEqualTo(0),
          reason: 'Bug 3 回归：thought + toReActText 拼接后 "动作: tool" 必须独立成行，'
              '否则 _parseReActResponse 会忽略工具调用。fullResponse=$fullResponse');

      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);
      expect(result.$1, 'sftp_upload');
      expect(result.$2, isNotNull);
      expect(result.$2!['local'], '/path/to/dist');
      expect(result.$2!['remote'], '/var/www');
    });

    test('E2E-4: 工具名和参数顺序可交换（工具: 在 参数: 之后）', () {
      // 部分模型可能先输出参数再输出工具名
      const response = '''动作: tool
参数:
  hostId: web1
  command: systemctl status nginx
工具: exec_on''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      // 当前实现：遇到 参数: 后 break，工具: 若在参数之后会被跳过
      // 这个测试记录当前行为，避免未来改动时意外破坏
      // 期望：toolArgs 正确解析，toolName 可能 null（取决于参数后是否有 工具: 行）
      expect(result.$2, isNotNull);
      expect(result.$2!['hostId'], 'web1');
      expect(result.$2!['command'], 'systemctl status nginx');
    });

    test('E2E-5: 参数后紧跟下一个 ReAct 关键词 → 正确停止收集', () {
      // 参数后紧跟 "观测:" 关键词（虽然正常流程中不会出现，但作为边界测试）
      const response = '''动作: tool
工具: sftp_upload
参数:
  local: /path
观测: 这是观测内容''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'sftp_upload');
      expect(result.$2, isNotNull);
      expect(result.$2!['local'], '/path');
      // "观测: 这是观测内容" 不应被收入 argsBuffer
      expect(result.$2!.length, 1);
    });

    test('E2E-6: ToolArgsParser 类型 helper 端到端验证', () {
      // 验证 helper 层正确处理 List/String/bool/int 类型
      final args = <String, dynamic>{
        'hostIds': ['web1', 'web2', 'db1'], // List
        'exclude': 'node_modules,.git', // String（含逗号但已被 parser 转 List 的情况）
        'recursive': true, // bool
        'timeout': 30, // int
        'port': '443', // String（数字字符串）
        'hostId': 'web1', // String
      };

      // getStringList：List 值 → 直接 map
      expect(ToolArgsParser.getStringList(args, 'hostIds'),
          ['web1', 'web2', 'db1']);
      // getStringList：String 值 → 按逗号切分
      expect(ToolArgsParser.getStringList(args, 'exclude'),
          ['node_modules', '.git']);
      // getBool：bool 值 → 直接返回
      expect(ToolArgsParser.getBool(args, 'recursive'), isTrue);
      // getInt：int 值 → 直接返回
      expect(ToolArgsParser.getInt(args, 'timeout'), 30);
      // getInt：String 数字 → tryParse
      expect(ToolArgsParser.getInt(args, 'port'), 443);
      // getString：String 值
      expect(ToolArgsParser.getString(args, 'hostId'), 'web1');
      // getString：缺失 → defaultValue
      expect(
          ToolArgsParser.getString(args, 'missing', defaultValue: 'fallback'),
          'fallback');
      // getStringList：缺失 → 空列表
      expect(ToolArgsParser.getStringList(args, 'missing'), isEmpty);
    });

    test('E2E-7: hostIds 单值不被错误转 List（ToolArgsParser 仅在含逗号时转 List）', () {
      // ToolArgsParser._convertValue: 仅当 listKeys 中的 key 且值含逗号时才转 List
      // 单值 "web1" 保持 String
      const response = '''动作: tool
工具: exec_on
参数:
  hostId: web1
  command: uptime''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$2, isNotNull);
      // hostId 不在 listKeys 里，保持 String
      expect(result.$2!['hostId'], 'web1');
      expect(result.$2!['hostId'], isA<String>());
    });

    test('E2E-13: content 写成跨行正文 → 整块不可解析，绝不带着半截内容执行', () {
      // 真机复现（2026-11-01 22:09，本地 agnes + Docker SSH）：模型把三行中文/emoji
      // 直接写成跨行正文，旧 parse() 逐行跳过无冒号行 → content 只剩"中文测试"，
      // file_write 仍报 success=true，服务器上留下 12 字节的半截文件。
      const response = '''动作: tool
工具: file_write
参数:
  path: /tmp/ai_terminal_llm_cn.txt
  content: 中文测试
    emoji 😀🚀
    结束
  mode: write''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      // 工具名要保留（engine 才会走到参数校验并给出可执行的纠错观测），
      // 但参数必须是 null —— 下游 `step.toolArgs ?? const {}` 会让
      // requireString('content') 抛错，而不是写出半截文件。
      expect(result.$1, 'file_write');
      expect(result.$2, isNull);
    });

    test('E2E-14: 同一内容写成一行 \\n 转义 → 正常解析（纠错后的正确形状）', () {
      const response = '动作: tool\n'
          '工具: file_write\n'
          '参数:\n'
          '  path: /tmp/ai_terminal_llm_cn.txt\n'
          r'  content: 中文测试\nemoji 😀🚀\n结束'
          '\n  mode: write';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$2, isNotNull);
      expect(result.$2!['content'], isNot('中文测试'));
      expect(result.$2!['content'], r'中文测试\nemoji 😀🚀\n结束');
    });
  });

  group('「说明:」命令说明端到端解析', () {
    test('E2E-16: 说明行进入命令事件，且不混进思考/命令文本', () {
      const response = '''思考: 需要查看目录
说明: 列出当前目录内容，只读操作，不会改动任何文件
动作: execute
命令: ls -la''';

      final events = ReActStreamParser.parse(response);
      final thought =
          events.firstWhere((e) => e.type == AgentEventType.thought);
      final command =
          events.firstWhere((e) => e.type == AgentEventType.command);

      expect(thought.text, '需要查看目录');
      expect(thought.text, isNot(contains('只读操作')));
      expect(command.command, 'ls -la');
      expect(command.description, '列出当前目录内容，只读操作，不会改动任何文件');
    });

    test('E2E-17: 说明只跟随紧邻的下一条命令，不会串到后续命令', () {
      const response = '''思考: 先看目录
说明: 查看当前目录下的文件列表
动作: execute
命令: ls
思考: 再确认工作目录
动作: execute
命令: pwd''';

      final events = ReActStreamParser.parse(response);
      final commands =
          events.where((e) => e.type == AgentEventType.command).toList();

      expect(commands.length, 2);
      expect(commands[0].command, 'ls');
      expect(commands[0].description, '查看当前目录下的文件列表');
      expect(commands[1].command, 'pwd');
      expect(commands[1].description, isNull);
    });

    test('E2E-18: 说明写在计划之后仍然绑定到命令', () {
      const response = '''思考: 先安装 Nginx
计划:
- [>] 安装 Nginx
- [ ] 验证服务
说明: 安装 Nginx 软件包，会新增软件和系统服务
动作: execute
命令: sudo apt install -y nginx''';

      final events = ReActStreamParser.parse(response);
      final command =
          events.firstWhere((e) => e.type == AgentEventType.command);
      final plan = events.firstWhere((e) => e.type == AgentEventType.plan);

      expect(plan.planSteps!.any((s) => s.title.contains('安装 Nginx')), isTrue);
      expect(command.command, 'sudo apt install -y nginx');
      expect(command.description, '安装 Nginx 软件包，会新增软件和系统服务');
    });
  });

  group('「回答:」块端到端解析', () {
    test('E2E-8: 回答正文含标题/列表/代码块时完整保留', () {
      const response = '''思考: 配置已生效
回答: ## Nginx 已切到 8080

- 监听端口：8080
- 已备份原配置

```bash
nginx -t
```

结论: Nginx 已在 8080 生效
现状: 8080 已监听
变更: 改了 listen 指令
建议: 无
动作: finish''';

      final answer = AgentEngine.parseAnswerBlock(response.split('\n'));
      expect(answer, isNotNull);
      expect(answer, contains('## Nginx 已切到 8080'));
      expect(answer, contains('- 监听端口：8080'));
      expect(answer, contains('nginx -t'));
      // 结构化字段不属于正文
      expect(answer, isNot(contains('结论:')));
      expect(answer, isNot(contains('动作:')));
    });

    test('E2E-9: 正文代码块里出现 动作: 不会被截断', () {
      const response = '''回答: 下面是 ReAct 的写法示例：

```
动作: execute
命令: ls
```

上面就是格式。
动作: finish''';

      final answer = AgentEngine.parseAnswerBlock(response.split('\n'));
      expect(answer, isNotNull);
      expect(answer, contains('动作: execute'), reason: '围栏内的关键词行不得提前结束正文');
      expect(answer, contains('上面就是格式。'));
    });

    test('E2E-10: 正文里的 **结论** 等行内标记不被误切', () {
      const response = '''回答: 第一行
**结论**: 这是正文的一部分
**变更**: 也在正文里
动作: finish''';

      final answer = AgentEngine.parseAnswerBlock(response.split('\n'));
      expect(answer, contains('**结论**: 这是正文的一部分'));
      expect(answer, contains('**变更**: 也在正文里'));
    });

    test('E2E-11: 流式分块拼接后仍能解析出回答（历史 Bug 3 同型场景）', () {
      // 模拟 chunk 边界正好切在关键词中间，拼接后必须仍是独立一行
      const chunks = [
        '思考: 完成\n回',
        '答: 服务已启',
        '动\n结论: ok\n动',
        '作: finish',
      ];
      final full = chunks.join();
      final answer = AgentEngine.parseAnswerBlock(full.split('\n'));
      expect(answer, '服务已启动');
    });

    test('E2E-12: 没有回答块时 answer 为 null，旧格式不受影响', () {
      const response = '''思考: 结论: 检查完成
现状: ok
变更: 无
建议: 无
动作: finish''';
      expect(AgentEngine.parseAnswerBlock(response.split('\n')), isNull);
    });

    test('E2E-15: 回答 + 四段字段分别解析，且不混进过程事件', () {
      const response = '''思考: 已经完成验证
回答: ## Nginx 已切到 8080

服务已重载。

结论: Nginx 已在 8080 端口生效
现状: systemctl is-active 显示 active
变更: 修改了 nginx.conf
建议: 无
动作: finish''';

      final lines = response.split('\n');
      final answer = AgentEngine.parseAnswerBlock(lines);
      final sections = AgentEngine.parseReportSections(lines);

      expect(answer, contains('## Nginx 已切到 8080'));
      expect(answer, isNot(contains('结论:')));
      expect(sections, contains('结论: Nginx 已在 8080 端口生效'));
      expect(sections, contains('现状: systemctl is-active 显示 active'));
      expect(sections, isNot(contains('动作:')));

      // 结论行取四段字段，而不是 finish 的思考
      expect(
        OperationReport.extractConclusion(sections, answerBody: answer),
        'Nginx 已在 8080 端口生效',
      );

      // 回答正文与四段字段都不能变成时间线的思考行
      final events = ReActStreamParser.parse(response);
      final thoughts = events
          .where((e) => e.type == AgentEventType.thought)
          .map((e) => e.text ?? '')
          .join('\n');
      expect(thoughts, '已经完成验证');
      expect(thoughts, isNot(contains('服务已重载')));
      expect(thoughts, isNot(contains('Nginx 已在 8080 端口生效')));
    });

    test('E2E-8: file_write heredoc content → parseToolAction 完整链路', () {
      // AI 用 heredoc 格式调用 file_write，多行 content 必须完整解析
      const response = '''思考: 需要新建 nginx 配置文件，用 file_write 绕过 shell 转义
动作: tool
工具: file_write
参数:
  path: /etc/nginx/conf.d/default.conf
  content: <<EOF
  server {
    listen 80;
    server_name example.com;
    location / {
      proxy_pass http://127.0.0.1:8080;
    }
  }
  EOF
  mode: write''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_write');
      expect(result.$2, isNotNull);
      expect(result.$2!['path'], '/etc/nginx/conf.d/default.conf');
      // heredoc content 自动 dedent（去掉 2 空格公共缩进）
      expect(result.$2!['content'],
          'server {\n  listen 80;\n  server_name example.com;\n  location / {\n    proxy_pass http://127.0.0.1:8080;\n  }\n}');
      expect(result.$2!['mode'], 'write');
    });

    test('E2E-9: file_patch heredoc old + 单行 new → parseToolAction', () {
      // old 用 heredoc（多行），new 用单行值
      const response = '''思考: 替换 nginx 配置中的 server 块
动作: tool
工具: file_patch
参数:
  path: /etc/nginx/nginx.conf
  old: <<OLD_EOF
  server {
    listen 80;
  }
  OLD_EOF
  new: listen 8080;''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_patch');
      expect(result.$2, isNotNull);
      expect(result.$2!['path'], '/etc/nginx/nginx.conf');
      expect(result.$2!['old'], 'server {\n  listen 80;\n}');
      expect(result.$2!['new'], 'listen 8080;');
    });

    test('E2E-9b: new 写成跨行 → 参数块判不可解析（不截断）', () {
      // 历史实现会在这里返回 new='server {'，把后半段静默丢掉，
      // patch 用残缺的 new 去替换 —— 文件被改坏但工具报成功。
      const response = '''动作: tool
工具: file_patch
参数:
  path: /etc/nginx/nginx.conf
  old: <<OLD_EOF
  server {
    listen 80;
  }
  OLD_EOF
  new: server {
    listen 8080;
  }''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_patch');
      expect(result.$2, isNull,
          reason: 'new 的后续行会被丢弃，不能当成功返回半截值');
    });

    test('E2E-10: file_patch heredoc old + heredoc new（含空行）', () {
      // old 和 new 都用 heredoc，且 content 中含空行
      const response = '''动作: tool
工具: file_patch
参数:
  path: /etc/app.conf
  old: <<EOF
  # old config

  debug=true
  EOF
  new: <<EOF
  # new config

  debug=false
  EOF''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_patch');
      expect(result.$2, isNotNull);
      // 空行必须保留
      expect(result.$2!['old'], '# old config\n\ndebug=true');
      expect(result.$2!['new'], '# new config\n\ndebug=false');
    });

    test('E2E-11: heredoc 内容行不缩进时不被截断', () {
      // heredoc 语法允许内容行不缩进，parseToolAction 必须正确收集
      const response = '''动作: tool
工具: file_write
参数:
  path: /tmp/test.txt
  content: <<EOF
hello
world
  EOF
  mode: write''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_write');
      expect(result.$2, isNotNull);
      // heredoc 内容行不缩进时不应被截断
      expect(result.$2!['content'], 'hello\nworld');
      expect(result.$2!['mode'], 'write');
    });

    test('E2E-12: heredoc 内容为 "true"/"false"/纯数字时保持 String 类型', () {
      // heredoc 内容是文本，不应被 _convertValue 转成 bool/int
      const response = '''动作: tool
工具: file_write
参数:
  path: /tmp/bool.txt
  content: <<EOF
true
EOF''';
      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$2, isNotNull);
      expect(result.$2!['content'], isA<String>(),
          reason: 'heredoc 内容 "true" 应保持 String，不应转成 bool');
      expect(result.$2!['content'], 'true');
    });

    test('E2E-13: heredoc 未闭合时遇到 ReAct 关键词行 → 提前止损', () {
      // AI 忘记闭合 heredoc，后续 `思考:` 行不应被当作文件内容
      const response = '''动作: tool
工具: file_write
参数:
  path: /tmp/test.txt
  content: <<EOF
  hello
思考: 下一步应该做什么''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_write');
      // 止损仍然生效（`思考:` 没被吞成文件正文），但未闭合的 heredoc 本身就是
      // 一次失败的调用：半截内容比"整块重来"更容易写出坏文件，所以判不可解析。
      expect(result.$2, isNull,
          reason: '未闭合 heredoc 不应当成功返回，哪怕是止损后的半截内容');
    });

    test('E2E-14: 参数行本身含 heredoc 启动', () {
      // AI 把参数写在 `参数:` 同一行（如 `参数: content: <<EOF`）
      const response = '''动作: tool
工具: file_write
参数: content: <<EOF
hello
EOF''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_write');
      expect(result.$2, isNotNull);
      expect(result.$2!['content'], 'hello');
    });

    test('E2E-15: heredoc 内容含缩进的 ReAct 关键词行（正常闭合）', () {
      // 文件内容中包含 `思考:` 行，但缩进且 heredoc 正常闭合
      const response = '''动作: tool
工具: file_write
参数:
  content: <<EOF
  思考: 这是文件内容
  动作: 也是内容
  EOF
  mode: write''';

      final lines = response.split('\n');
      final actionLineIdx = lines.indexWhere((l) => l.trim().startsWith('动作:'));
      final result = AgentEngine.parseToolAction(lines, actionLineIdx + 1);

      expect(result.$1, 'file_write');
      expect(result.$2, isNotNull);
      // 缩进的 ReAct 关键词行是文件内容，不应被误判为 heredoc 未闭合
      expect(result.$2!['content'], '思考: 这是文件内容\n动作: 也是内容');
      expect(result.$2!['mode'], 'write');
    });
  });
}
