// 可逆性判定（优化方案 §6 / 验收 C-2、C-3、C-4）。
//
// 这一层的价值不在"枚举有四个值"，而在于**不许把判不出来的说成不可逆**。
// 所以用例刻意贴着三件事写：
//   1. 我们确实知道回不去（批量删除、管道执行外部代码）→ none
//   2. 我们知道能回去（执行前会全量备份）→ full
//   3. 我们不知道（目标不明的自研脚本）→ unknown，且不得与 none 同款文案
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/reversibility.dart';
import 'package:ai_terminal/services/tool_capabilities.dart';
import 'package:ai_terminal/services/local_file_tools.dart';
import 'package:ai_terminal/utils/rollback_advisor.dart';

void main() {
  group('C-2 大目录 / 批量删除不可逆', () {
    test('删除大目录标 none 并给出可执行的手动快照建议', () {
      final v = ReversibilityAssessor.forCommand('rm -rf /var/www/html');
      expect(v.applicable, isTrue);
      expect(v.level, Reversibility.none);
      expect(v.manualHint, contains('cp -a'));
      expect(v.manualHint, contains('/var/www/html'));
    });

    test('find -delete / xargs rm 也不假装能回滚', () {
      for (final c in [
        'find /var/log -name "*.log" -delete',
        'find /tmp -type f | xargs rm -f',
        'rm -r /opt/app',
      ]) {
        expect(ReversibilityAssessor.forCommand(c).level, Reversibility.none,
            reason: '$c 应判为不可逆');
      }
    });

    test('管道执行外部代码同样不可逆', () {
      expect(ReversibilityAssessor.forCommand('curl http://x/y.sh | sh').level,
          Reversibility.none);
      expect(ReversibilityAssessor.forCommand('wget -qO- http://x | bash').level,
          Reversibility.none);
    });
  });

  group('C-3 有备份 vs 没备份可区分', () {
    test('file_write 声明 full，sftp_upload 声明 none，两者文案不同', () {
      final write = ReversibilityAssessor.forTool(FileWriteTool().capabilities);
      final upload = ReversibilityAssessor.forTool(SftpUploadTool().capabilities);

      expect(write.level, Reversibility.full);
      expect(upload.level, Reversibility.none);
      expect(write.level, isNot(upload.level), reason: '两类工具不能同一档');
      expect(write.note, isNot(upload.note), reason: '说明也要能区分');
    });

    test('配置文件修改判 full（执行前会全量备份）', () {
      final v = ReversibilityAssessor.forCommand(
          "sed -i 's/a/b/' /etc/nginx/nginx.conf");
      expect(v.level, Reversibility.full);
      // 结论有前提，前提必须写在说明里，不能只给结论
      expect(v.note, contains('备份'));
    });

    test('重定向覆盖写也判 full', () {
      expect(
          ReversibilityAssessor.forCommand('echo x > /etc/nginx/conf.d/a.conf')
              .level,
          Reversibility.full);
    });
  });

  group('C-4 unknown 不被静默当作 none', () {
    test('目标不明的自研脚本判 unknown', () {
      final v = ReversibilityAssessor.forCommand('./deploy.sh --apply');
      expect(v.level, Reversibility.unknown,
          reason: '看不懂的命令是"不知道"，不是"确定回不去"');
      expect(v.level, isNot(Reversibility.none));
      expect(v.note, isNotEmpty);
    });

    test('工具自己声明 unknown 时如实显示 unknown', () {
      final v = ReversibilityAssessor.forTool(
          ToolCapabilities.forKind(ToolKind.orchestration));
      expect(v.level, Reversibility.unknown);
      expect(v.note, isNotEmpty);
    });

    test('只读命令不挂徽标（不给无害命令刷红标）', () {
      for (final c in ['ls -la', 'cat /etc/hosts', 'df -h', 'ps aux']) {
        final v = ReversibilityAssessor.forCommand(c);
        expect(v.applicable, isFalse, reason: '$c 不该有可逆性徽标');
      }
    });
  });

  group('工具声明与命令剖析取更严重的一方', () {
    test('exec_on 里跑 rm -rf 时，命令的 none 覆盖工具的 unknown', () {
      final caps = ToolCapabilities.forKind(ToolKind.orchestration);
      final plain = ReversibilityAssessor.forTool(caps);
      final withCmd =
          ReversibilityAssessor.forTool(caps, command: 'rm -rf /var/www');

      expect(plain.level, Reversibility.unknown);
      expect(withCmd.level, Reversibility.none,
          reason: '不能因为工具只声明到"编排"就掩盖命令本身不可逆');
      expect(withCmd.note, contains('unknown'), reason: '要说明两个结论都看到了');
      expect(withCmd.note, contains('none'));
    });

    test('工具会备份但顺带重启服务时，取更差的那档（partial）', () {
      final caps = FileWriteTool().capabilities; // full（文件确实备份了）
      final v = ReversibilityAssessor.forTool(caps, command: 'systemctl restart nginx');
      // 文件能还原，但服务内存态回不来 —— 整体就是"部分可恢复"。
      // 取更好的那档会让用户以为连服务状态都能回到原样。
      expect(v.level, Reversibility.partial);
    });
  });

  group('软件包 / 服务 / 权限是"可部分恢复"', () {
    test('三类都判 partial 且有各自的说明', () {
      final pkg = ReversibilityAssessor.forCommand('apt install nginx');
      final svc = ReversibilityAssessor.forCommand('systemctl restart nginx');
      final perm = ReversibilityAssessor.forCommand('chmod 777 /etc/passwd');

      expect(pkg.level, Reversibility.partial);
      expect(svc.level, Reversibility.partial);
      expect(perm.level, Reversibility.partial);
      // 同档不同因：三句说明必须各自成立，不能一句话对付
      expect({pkg.note, svc.note, perm.note}.length, 3);
    });
  });
  // 回归（本轮 review 发现）：`forTool` 曾经对**所有**工具都返回
  // `level: none` —— 包括 `local_file_read` / `fetch_url`。渲染层拿到
  // `'none'` 就会挂"不可回滚"红标，于是每次读文件都在喊狼来了。
  group('无副作用工具不参与可逆性', () {
    test('只读工具（真实实例）→ notApplicable', () {
      final v = ReversibilityAssessor.forTool(LocalFileReadTool().capabilities);
      expect(v.applicable, isFalse,
          reason: '不改变状态的工具没有"回滚"这回事，不能给结论');
    });

    test('网络工具 → notApplicable（请求本身不需要撤销）', () {
      final v = ReversibilityAssessor.forTool(
          ToolCapabilities.forKind(ToolKind.network));
      expect(v.applicable, isFalse);
    });

    test('破坏性工具仍要给结论（不能被一起放过）', () {
      final v = ReversibilityAssessor.forTool(
          ToolCapabilities.forKind(ToolKind.destructive));
      expect(v.applicable, isTrue);
      expect(v.level, Reversibility.none);
    });

    test('写工具仍要给结论', () {
      final v = ReversibilityAssessor.forTool(
          ToolCapabilities.forKind(ToolKind.write));
      expect(v.applicable, isTrue);
      expect(v.level, Reversibility.unknown);
    });
  });

  // 回归（本轮 review 发现）：`mv /etc/a.conf /etc/` 曾被解析成目标 `/etc/`
  // ——一个目录。`buildBackupCommand` 对它执行 `[ -f /etc/ ]` 必然为假，
  // 备份被静默跳过，徽标却写着"可完整回滚"。
  group('移动/复制到目录：目标要落到具体文件，且不许虚报 full', () {
    test('mv 到目录 → 目标是目录里的同名文件', () {
      final t = RollbackAdvisor.analyze('mv /etc/a.conf /etc/')!;
      expect(t.name, '/etc/a.conf');
      expect(t.name.endsWith('/'), isFalse, reason: '目标不能停在目录上');
      expect(t.movesSource, isTrue);
    });

    test('cp 到目录 → 同样落到具体文件（源不受影响）', () {
      final t = RollbackAdvisor.analyze('cp a.conf /etc/')!;
      expect(t.name, '/etc/a.conf');
      expect(t.movesSource, isFalse);
    });

    test('mv 的最高结论是 unknown，不是 full', () {
      // 移动会同时改动源与目标，而备份只覆盖目标一侧 —— 承诺 full 就是撒谎
      for (final c in ['mv /etc/a.conf /etc/', 'mv /etc/a.conf /etc/b.conf']) {
        final v = ReversibilityAssessor.forCommand(c);
        expect(v.level, Reversibility.unknown, reason: c);
        expect(v.note, contains('源'));
      }
    });

    test('所有"复制/移动到目录"的形态都不会把目录当备份目标', () {
      // 备份命令会对目标跑 `[ -f x ]`：目标是目录时必然为假，
      // 于是"已备份"变成一句谎话。这条断言盯的是**目标形状**本身。
      for (final c in [
        'mv /etc/a.conf /etc/',
        'cp /etc/a.conf /etc/',
        'mv /var/www/index.html /var/www/html/',
      ]) {
        final t = RollbackAdvisor.analyze(c)!;
        expect(t.name.endsWith('/'), isFalse, reason: '$c 的目标停在目录上');
      }
    });
  });
}
