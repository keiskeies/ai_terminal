// 确认卡上的可逆性徽标（§6.4 / 验收 C-2、C-3、C-4）。
//
// 单测判定层只证明"结论对不对"，这里证明"用户能不能看见、能不能分辨" ——
// 一个把 unknown 渲染成 none 的 UI，会让判定层的诚实全部作废。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme_colors.dart';
import 'package:ai_terminal/l10n/app_localizations_en.dart';
import 'package:ai_terminal/widgets/agent_command_block.dart';

Widget _host({
  required String command,
  bool isTool = false,
  String? reversibility,
  String? riskLevel,
  String? confirmContext,
}) {
  return MaterialApp(
    theme: ThemeData.dark(),
    home: Scaffold(
      body: Builder(
        builder: (context) => AgentCommandBlock(
          command: command,
          tc: ThemeColors.of(context),
          isTool: isTool,
          reversibility: reversibility,
          confirmContext: confirmContext,
          riskLevel: riskLevel,
          executed: false,
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(() => L10n.setup(AppLocalizationsEn()));

  group('shell 命令：按剖析结论显示', () {
    testWidgets('删大目录显示不可回滚，并给出可执行的手动快照建议', (tester) async {
      await tester.pumpWidget(_host(command: 'rm -rf /var/www/html'));

      expect(find.text('Not reversible'), findsOneWidget);
      // §6.4-3：不能只说"回滚不了"，要给一条当场能用的补救命令
      expect(find.textContaining('cp -a'), findsOneWidget);
    });

    testWidgets('改配置文件显示可完整回滚', (tester) async {
      await tester.pumpWidget(
          _host(command: "sed -i 's/a/b/' /etc/nginx/nginx.conf"));

      expect(find.text('Fully restorable'), findsOneWidget);
      expect(find.text('Not reversible'), findsNothing);
    });

    testWidgets('只读命令不挂徽标（不给无害命令刷红标）', (tester) async {
      await tester.pumpWidget(_host(command: 'ls -la /var/log'));

      expect(find.text('Not reversible'), findsNothing);
      expect(find.text('Fully restorable'), findsNothing);
      expect(find.text('Restorability unknown'), findsNothing);
    });
  });

  group('工具调用：读事件里的快照', () {
    testWidgets('C-3 file_write(full) 与 sftp_upload(none) 可区分', (tester) async {
      await tester.pumpWidget(_host(
        command: 'file_write\n  path: /etc/nginx.conf',
        isTool: true,
        reversibility: 'full',
      ));
      expect(find.text('Fully restorable'), findsOneWidget);

      await tester.pumpWidget(_host(
        command: 'sftp_upload\n  local: a.conf',
        isTool: true,
        reversibility: 'none',
      ));
      expect(find.text('Not reversible'), findsOneWidget);
      expect(find.text('Fully restorable'), findsNothing);
    });

    testWidgets('C-4 unknown 显示"无法判定"，不冒充"不可回滚"', (tester) async {
      await tester.pumpWidget(_host(
        command: 'exec_on\n  command: ./deploy.sh',
        isTool: true,
        reversibility: 'unknown',
      ));

      expect(find.text('Restorability unknown'), findsOneWidget);
      expect(find.text('Not reversible'), findsNothing,
          reason: '把不确定说成确定，等于给假确定性');
    });

    testWidgets('事件没带可逆性时不猜（宁可不显示）', (tester) async {
      await tester.pumpWidget(_host(
        command: 'exec_on\n  command: ./deploy.sh',
        isTool: true,
        reversibility: null,
      ));

      expect(find.text('Not reversible'), findsNothing);
      expect(find.text('Restorability unknown'), findsNothing);
    });
  });

  group('E-2 批量影响面', _confirmContextGroup);

  // 回归（本轮 review 发现）：工具块的展示串（`local_file_read\n  path: …`）
  // 不是 shell 命令。曾把它交给命令剖析器 → 未知程序 → 「不确定」→ 于是
  // **每次只读工具调用**都渲染一块风险面板（`执行工具调用，可能改动…`）。
  group('只读工具不渲染风险面板', _readToolGroup);
}

void _readToolGroup() {
  testWidgets('local_file_read：无徽标、无影响面板', (tester) async {
    await tester.pumpWidget(_host(
      command: 'local_file_read\n  path: /tmp/a.txt',
      isTool: true,
      // 引擎对 notApplicable 存 null（见 _handleToolAction 的注释）
      reversibility: null,
    ));

    expect(find.text('Not reversible'), findsNothing);
    expect(find.text('Fully restorable'), findsNothing);
    // 面板标题就是"整块风险说明有没有出现"的判据：只读工具不该有这一块
    expect(find.text('Change impact'), findsNothing,
        reason: '只读工具不该渲染风险面板（每次读文件都弹一块就是噪音）');
  });

  testWidgets('破坏性工具仍然有结论（修复不能把有风险的一起藏起来）', (tester) async {
    await tester.pumpWidget(_host(
      command: 'local_file_delete\n  path: /tmp/a.txt',
      isTool: true,
      reversibility: 'none',
    ));

    expect(find.text('Not reversible'), findsOneWidget);
    expect(find.text('Change impact'), findsOneWidget,
        reason: '有风险的工具必须照旧显示面板');
  });
}

// E-2：批量确认必须说清"打到几台"，且它不能挤掉可逆性徽标与影响说明。
void _confirmContextGroup() {
  testWidgets('批量影响面显示在影响说明之前', (tester) async {
    await tester.pumpWidget(_host(
      command: 'exec_batch\n  command: systemctl restart nginx',
      isTool: true,
      reversibility: 'partial',
      confirmContext: '将在 5 台主机上执行：web1、web2、db1 等 5 台',
    ));

    expect(find.textContaining('将在 5 台主机上执行'), findsOneWidget);
    // 徽标与影响面同时在场：风险等级不能因为多了两行文字就被挤掉
    expect(find.text('Partially restorable'), findsOneWidget);
  });

  testWidgets('单机操作不显示影响面（避免噪音盖住真正需要警觉的条目）', (tester) async {
    await tester.pumpWidget(_host(
      command: 'file_write\n  path: /etc/a.conf',
      isTool: true,
      reversibility: 'full',
      confirmContext: null,
    ));

    expect(find.textContaining('台主机'), findsNothing);
  });
}
