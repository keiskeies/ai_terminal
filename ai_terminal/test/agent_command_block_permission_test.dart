import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme_colors.dart';
import 'package:ai_terminal/l10n/app_localizations_en.dart';
import 'package:ai_terminal/models/change_plan.dart';
import 'package:ai_terminal/widgets/agent_command_block.dart';

const _blockedCmd = 'rm -f /etc/systemd/system/virt-edid.service';

Widget _host({
  required String? permissionDecision,
  String? pendingConfirmCommand,
}) {
  return MaterialApp(
    theme: ThemeData.dark(),
    home: Scaffold(
      body: Builder(
        builder: (context) => AgentCommandBlock(
          command: _blockedCmd,
          tc: ThemeColors.of(context),
          riskLevel: 'blocked',
          permissionDecision: permissionDecision,
          pendingConfirmCommand: pendingConfirmCommand,
          onConfirm: (_) {},
          onReject: () {},
        ),
      ),
    ),
  );
}

Widget _planHost(ChangePlan plan) {
  return MaterialApp(
    theme: ThemeData.dark(),
    home: Scaffold(
      body: Builder(
        builder: (context) => AgentCommandBlock(
          command: 'echo x >> /etc/nginx/nginx.conf',
          tc: ThemeColors.of(context),
          riskLevel: 'warn',
          permissionDecision: 'confirm',
          pendingConfirmCommand: 'echo x >> /etc/nginx/nginx.conf',
          pendingChangePlan: plan,
          onConfirm: (_) {},
          onReject: () {},
        ),
      ),
    ),
  );
}

ChangePlan _plan({
  ChangeDryRun? dryRun,
  bool impactVerified = false,
}) {
  return ChangePlan(
    id: 'p1',
    taskId: 't1',
    hostId: 'local',
    targetType: ChangePlanTargetType.file,
    target: '/etc/nginx/nginx.conf',
    command: 'echo x >> /etc/nginx/nginx.conf',
    riskLevel: ChangePlanRisk.warn,
    affectedFiles: const ['/etc/nginx/nginx.conf'],
    affectedServices: const ['nginx'],
    affectedHosts: const ['local'],
    rollbackPlan: 'restore from checkpoint',
    verifyPlan: const ['systemctl is-active nginx'],
    dryRun: dryRun,
    createdAt: DateTime.utc(2026, 12, 4),
    impactVerified: impactVerified,
  );
}

void main() {
  setUpAll(() => L10n.setup(AppLocalizationsEn()));

  testWidgets('blocked 等待确认时显示需确认和批准入口，不再显示已拦截', (tester) async {
    await tester.pumpWidget(_host(
      permissionDecision: 'confirm',
      pendingConfirmCommand: _blockedCmd,
    ));

    expect(find.text('Needs confirmation'), findsOneWidget);
    expect(find.text('Blocked'), findsNothing);
    expect(find.text('Run'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('自动/全自动放行的 blocked 命令显示已放行', (tester) async {
    await tester.pumpWidget(_host(permissionDecision: 'execute'));

    expect(find.text('Allowed'), findsOneWidget);
    expect(find.text('Blocked'), findsNothing);
  });

  testWidgets('只读拒绝的 blocked 命令显示已拦截', (tester) async {
    await tester.pumpWidget(_host(permissionDecision: 'reject'));

    expect(find.text('Blocked'), findsOneWidget);
    expect(find.text('Allowed'), findsNothing);
  });

  testWidgets('旧事件没有 permissionDecision 时维持已拦截', (tester) async {
    await tester.pumpWidget(_host(permissionDecision: null));

    expect(find.text('Blocked'), findsOneWidget);
  });

  testWidgets('计划卡：预检不可用时明确标注且提示影响面未验证', (tester) async {
    await tester.pumpWidget(_planHost(_plan(
      dryRun: ChangeDryRun.unavailable('no validator'),
      impactVerified: false,
    )));

    expect(find.text('Change plan'), findsOneWidget);
    expect(find.text('Dry-run unavailable'), findsOneWidget);
    expect(
        find.text(
            'Impact inferred from paths; not verified against host profile'),
        findsOneWidget);
  });

  testWidgets('计划卡：预检通过且画像已验证', (tester) async {
    await tester.pumpWidget(_planHost(_plan(
      dryRun: const ChangeDryRun(
          available: true, success: true, command: 'nginx -t'),
      impactVerified: true,
    )));

    expect(find.text('Dry-run passed'), findsOneWidget);
    expect(
        find.text(
            'Impact inferred from paths; not verified against host profile'),
        findsNothing);
  });

  testWidgets('计划卡：预检失败必须显示失败而不是通过', (tester) async {
    await tester.pumpWidget(_planHost(_plan(
      dryRun: const ChangeDryRun(
          available: true,
          success: false,
          command: 'nginx -t',
          output: 'syntax error'),
      impactVerified: true,
    )));

    expect(find.text('Dry-run failed'), findsOneWidget);
    expect(find.text('Dry-run passed'), findsNothing);
  });
}
