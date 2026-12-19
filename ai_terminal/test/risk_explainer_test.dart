import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/tool_capabilities.dart';
import 'package:ai_terminal/utils/risk_explainer.dart';

void main() {
  group('RiskExplainer', () {
    test('restart service explains interruption and no auto rollback', () {
      final explanation = RiskExplainer.explain('sudo systemctl restart nginx');
      expect(explanation.impact, contains('重启服务'));
      expect(explanation.reason, isNotNull);
      expect(explanation.canRollback, isFalse);
      expect(explanation.rollbackCommand, isNull);
    });

    test('install explains dependency impact and provides rollback', () {
      final explanation = RiskExplainer.explain('sudo apt install nginx');
      expect(explanation.impact, contains('安装'));
      expect(explanation.canRollback, isTrue);
      expect(explanation.rollbackCommand, contains('remove nginx'));
    });

    test('permission change explains access impact without auto rollback', () {
      final explanation = RiskExplainer.explain('sudo chmod 777 /etc/nginx');
      expect(explanation.impact, contains('权限'));
      expect(explanation.canRollback, isFalse);
    });
  });

  group('RiskExplainer.explainTool', () {
    test('本机文件工具说本机，不说服务器', () {
      // 回归：工具展示串曾走 explain()，落到 other 分支写"修改服务器状态"，
      // 而 local_* 改的是跑 App 的这台机器——用户在错误前提下点批准。
      for (final name in [
        'local_file_delete',
        'local_file_write',
        'local_file_patch',
        'local_file_move',
      ]) {
        final impact = RiskExplainer.explainTool(name).impact;
        expect(impact, contains('本机'), reason: '$name 改的是本机');
        expect(impact, isNot(contains('服务器')));
      }
    });

    test('改远程的工具点名远程，不冒充本机操作', () {
      bool mentionsRemote(String s) =>
          s.contains('服务器') ||
          s.contains('远程') ||
          s.contains('远端') ||
          s.contains('主机');
      for (final name in [
        'file_write',
        'file_patch',
        'sftp_upload',
        'upload_to',
        'broadcast_upload',
        'exec_on',
        'exec_batch',
      ]) {
        expect(mentionsRemote(RiskExplainer.explainTool(name).impact), isTrue,
            reason: '$name 动的是别的机器，文案必须点名');
      }
    });

    test('只读工具声明不改动状态', () {
      for (final name in [
        'local_file_read',
        'local_dir_list',
        'local_file_search',
        'project_analyze',
      ]) {
        expect(RiskExplainer.explainTool(name).impact, contains('只读'));
      }
    });

    test('只有真会备份的工具才承诺备份', () {
      // 过度承诺安全性比不承诺更糟：用户会因此省掉自己该做的快照
      for (final name in [
        'local_file_write',
        'local_file_patch',
        'file_write',
        'file_patch',
      ]) {
        expect(RiskExplainer.explainTool(name).impact, contains('自动备份'),
            reason: '$name 覆盖前会备份，文案可以与实现一致');
      }
      for (final name in [
        'sftp_upload',
        'sftp_download',
        'upload_to',
        'broadcast_upload',
        'file_sync',
        'collect_file',
      ]) {
        expect(RiskExplainer.explainTool(name).impact, isNot(contains('自动备份')),
            reason: '$name 不备份，文案不能声称会备份');
      }
    });

    test('影响文案与还原文案不互相打脸', () {
      // 曾出现 impact 说"可从台账还原"、下一行却说"无自动回滚，建议先快照"
      final delete = RiskExplainer.explainTool('local_file_delete');
      expect(delete.restoreHint, contains('回收区'));
      expect(RiskExplainer.explainTool('local_file_read').restoreHint,
          contains('只读'));
      // 没有还原路径的工具保持 null，让 UI 给出"无自动回滚"的真实提示
      expect(RiskExplainer.explainTool('sftp_upload').restoreHint, isNull);
      expect(RiskExplainer.explainTool('exec_batch').restoreHint, isNull);
    });

    test('工具影响说明不预测回滚命令', () {
      // 工具的回滚由台账（备份 / 回收区还原）负责，这里编造 shell 命令会误导
      final explanation = RiskExplainer.explainTool('local_file_delete');
      expect(explanation.rollbackCommand, isNull);
      expect(explanation.canRollback, isFalse);
    });

    test('未登记的工具不猜影响哪台机器', () {
      final explanation = RiskExplainer.explainTool('future_mystery_tool');
      expect(explanation.impact, isNot(contains('本机')));
      expect(explanation.impact, isNot(contains('服务器')));
    });

    test('注册表里的每个工具都有具体影响说明，不落到兜底文案', () {
      final registry = AgentToolRegistry()..enableWebTools();
      for (final tool in registry.all) {
        expect(RiskExplainer.explainTool(tool.name).impact,
            isNot('执行工具调用，可能改动当前会话之外的状态'),
            reason: '${tool.name} 新增后必须补影响文案：兜底文案让用户在'
                '不知道影响哪台机器的情况下批准');
      }
    });
  });

  // ─────────────────────────────────────────────────────────────
  // 台账记录解释：按 source 分流到命令剖析 / 工具影响表，
  // 不拿展示串反推工具名（design §4.4）
  // ─────────────────────────────────────────────────────────────
  group('RiskExplainer.explainRecord（台账记录解释）', () {
    ChangeRecord rec({
      required String id,
      required String command,
      ChangeType type = ChangeType.other,
      String? source,
    }) =>
        ChangeRecord(
          id: id,
          hostId: 'web-01',
          command: command,
          type: type,
          source: source,
          timestamp: DateTime(2026, 12, 1),
          success: true,
        );

    test('shell 来源：与 explain(command) 同口径（不另起一份文案）', () {
      final record = rec(
        id: 'r-shell',
        command: 'sudo systemctl restart nginx',
        type: ChangeType.restartService,
        source: ChangeRecordSource.shell,
      );
      final got = RiskExplainer.explainRecord(record);
      final expected = RiskExplainer.explain(record.command);

      expect(got.impact, expected.impact);
      expect(got.impact, contains('重启服务'));
      expect(got.reason, expected.reason);
      expect(got.reason, isNotNull);
      expect(got.rollbackCommand, expected.rollbackCommand);
      expect(got.canRollback, expected.canRollback);
      expect(got.canRollback, isFalse, reason: '重启没有自动回滚命令');
      expect(got.restoreHint, isNull, reason: 'shell 命令没有"工具还原提示"');
      expect(got.reversibility, isNotNull);
      expect(got.reversibility!.level, expected.reversibility!.level);
      expect(got.reversibility!.applicable, expected.reversibility!.applicable);
    });

    test('shell 来源的安装命令：保留可回滚命令与影响说明', () {
      final record = rec(
        id: 'r-install',
        command: 'sudo apt install nginx',
        type: ChangeType.install,
        source: ChangeRecordSource.shell,
      );
      final got = RiskExplainer.explainRecord(record);
      expect(got.impact, contains('安装'));
      expect(got.canRollback, isTrue);
      expect(got.rollbackCommand, contains('remove nginx'));
    });

    test('runbook / batch 也按命令剖析（不当作工具名去查工具表）', () {
      for (final src in [ChangeRecordSource.runbook, ChangeRecordSource.batch]) {
        final record = rec(
          id: 'r-$src',
          command: 'sudo apt install nginx',
          type: ChangeType.install,
          source: src,
        );
        final got = RiskExplainer.explainRecord(record);
        expect(got.impact, RiskExplainer.explain('sudo apt install nginx').impact,
            reason: src);
        expect(got.canRollback, isTrue, reason: '$src 的命令仍可生成回滚命令');
        expect(got.restoreHint, isNull, reason: '$src 不是工具，不查工具表');
      }
    });

    test('文件工具来源：走 explainTool，影响来自工具表，可逆性 full', () {
      final record = rec(
        id: 'r-patch',
        command: 'file_patch /etc/nginx/nginx.conf',
        type: ChangeType.fileOperation,
        source: 'file_patch',
      );
      final caps = AgentToolRegistry.capabilitiesFor('file_patch');
      expect(caps, isNotNull);

      final got = RiskExplainer.explainRecord(record, caps: caps);

      expect(got.impact, contains('替换'),
          reason: '工具影响文案来自工具表，不按展示串猜成 shell 命令');
      expect(got.impact, contains('自动备份'));
      expect(got.restoreHint, contains('备份'));
      expect(got.rollbackCommand, isNull, reason: '工具没有 shell 回滚命令，不能编一条出来');
      expect(got.canRollback, isFalse);
      expect(got.reversibility, isNotNull);
      expect(got.reversibility!.applicable, isTrue);
      expect(got.reversibility!.level, Reversibility.full);

      // 与直接调 explainTool 一致（共用同一份文案与判定，不复制）
      final direct = RiskExplainer.explainTool('file_patch', caps: caps);
      expect(got.impact, direct.impact);
      expect(got.restoreHint, direct.restoreHint);
      expect(got.reversibility!.level, direct.reversibility!.level);
    });

    test('文件工具来源但 caps=null：影响文案仍来自工具表，只是没有可逆性结论', () {
      final record = rec(
        id: 'r-patch-nocaps',
        command: 'file_patch /etc/nginx/nginx.conf',
        type: ChangeType.fileOperation,
        source: 'file_patch',
      );
      final got = RiskExplainer.explainRecord(record);

      expect(got.impact, RiskExplainer.explainTool('file_patch').impact);
      expect(got.impact, contains('替换'));
      expect(got.impact, contains('自动备份'));
      expect(got.restoreHint, contains('备份'));
      expect(got.reversibility, isNull, reason: '拿不到能力矩阵就不给可逆性等级，不猜');
    });

    test('本机工具来源（local_file_delete）：说本机不说服务器，caps 判为 full', () {
      final record = rec(
        id: 'r-local-del',
        command: 'local_file_delete /var/app/old.conf',
        type: ChangeType.fileOperation,
        source: 'local_file_delete',
      );
      final caps = AgentToolRegistry.capabilitiesFor('local_file_delete');
      expect(caps, isNotNull);

      final got = RiskExplainer.explainRecord(record, caps: caps);

      expect(got.impact, contains('本机'));
      expect(got.impact, isNot(contains('服务器')));
      expect(got.restoreHint, contains('回收区'));
      expect(got.reversibility, isNotNull);
      expect(got.reversibility!.applicable, isTrue);
      expect(got.reversibility!.level, Reversibility.full);
    });

    test('旧记录 source=null：等同 explain(command)；fileOperation 标记为旧文件工具记录供 UI 降级', () {
      final legacy = rec(
        id: 'old-1',
        command: 'sudo apt install nginx',
        type: ChangeType.install,
      );
      expect(legacy.source, isNull);
      expect(legacy.hasUnknownSource, isTrue);
      expect(legacy.isLegacyFileToolRecord, isFalse,
          reason: '安装命令不按文件工具降级');
      final got = RiskExplainer.explainRecord(legacy);
      final expected = RiskExplainer.explain(legacy.command);
      expect(got.impact, expected.impact);
      expect(got.canRollback, expected.canRollback);
      expect(got.rollbackCommand, expected.rollbackCommand);

      final legacyFile = rec(
        id: 'old-2',
        command: 'file_write /etc/nginx/nginx.conf',
        type: ChangeType.fileOperation,
      );
      expect(legacyFile.hasUnknownSource, isTrue);
      expect(legacyFile.isLegacyFileToolRecord, isTrue,
          reason: '旧文件工具展示串不能按 shell 语法推断；UI 据此降级为只展示影响说明与已落库回滚事实');
      // 解释层仍给出按命令文本的说明；"是否降级展示"是页面依据上面 getter 的决定
      expect(RiskExplainer.explainRecord(legacyFile).impact,
          RiskExplainer.explain(legacyFile.command).impact);
    });

    test('新写入的文件工具记录不误判为旧记录', () {
      final r = rec(
        id: 'new-file',
        command: 'file_patch /etc/nginx/nginx.conf',
        type: ChangeType.fileOperation,
        source: 'file_patch',
      );
      expect(r.hasUnknownSource, isFalse);
      expect(r.isLegacyFileToolRecord, isFalse);
    });

    test('source 判定：命令级来源与工具来源互斥，空串等同未知', () {
      for (final s in ['shell', 'runbook', 'batch']) {
        expect(ChangeRecordSource.isCommandSource(s), isTrue, reason: s);
        expect(ChangeRecordSource.isToolSource(s), isFalse, reason: s);
      }
      expect(ChangeRecordSource.isToolSource('file_patch'), isTrue);
      expect(ChangeRecordSource.isToolSource('local_file_delete'), isTrue);
      expect(ChangeRecordSource.isToolSource(null), isFalse);
      expect(ChangeRecordSource.isToolSource(''), isFalse);
      expect(ChangeRecordSource.isCommandSource(null), isFalse);
      expect(ChangeRecordSource.isCommandSource(''), isFalse);

      final emptySource = rec(
        id: 'empty-src',
        command: 'sudo apt install nginx',
        type: ChangeType.install,
        source: '',
      );
      expect(emptySource.hasUnknownSource, isTrue);
      expect(emptySource.isLegacyFileToolRecord, isFalse);
      expect(RiskExplainer.explainRecord(emptySource).impact,
          RiskExplainer.explain('sudo apt install nginx').impact);
    });
  });

  group('AgentToolRegistry.capabilitiesFor 能力矩阵查询', () {
    test('file_patch 声明为 full（覆盖前自动备份），与注册表同源', () {
      final caps = AgentToolRegistry.capabilitiesFor('file_patch');
      expect(caps, isNotNull);
      expect(caps!.reversibility, Reversibility.full);
      expect(caps.recordsChange, isTrue);
      final fromRegistry = AgentToolRegistry().get('file_patch')!.capabilities;
      expect(caps.reversibility, fromRegistry.reversibility);
      expect(caps.blocksInReadOnly, fromRegistry.blocksInReadOnly);
      expect(caps.requiresConfirm, fromRegistry.requiresConfirm);
      expect(caps.recordsChange, fromRegistry.recordsChange);
    });

    test('sftp_upload 覆写为 none（覆盖远端且不备份，不能假装可还原）', () {
      final caps = AgentToolRegistry.capabilitiesFor('sftp_upload');
      expect(caps, isNotNull);
      expect(caps!.reversibility, Reversibility.none);
    });

    test('未知工具 / 空名返回 null（不猜能力）', () {
      expect(AgentToolRegistry.capabilitiesFor('unknown_tool_xyz'), isNull);
      expect(AgentToolRegistry.capabilitiesFor(''), isNull);
      expect(AgentToolRegistry.capabilitiesFor(null), isNull);
    });
  });
}
