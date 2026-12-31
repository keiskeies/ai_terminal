import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../models/host_memory.dart';
import '../models/knowledge_rule.dart';
import '../providers/knowledge_rule_provider.dart';
import '../services/daos.dart';
import '../widgets/host_memory_panel.dart';
import '../widgets/instrument.dart';
import 'knowledge_rules_page.dart';

/// 主机记忆页：按主机浏览/编辑 AI 沉淀的事实。
///
/// 记忆按 hostId 归属，不存在"全局记忆一览"的需求，因此入口是"先选主机
/// 再看记忆"。本地会话以 hostId='local' 参与，与 SSH 主机同构。
///
/// [initialHostId] 为空时停在主机选择列表；非空时直接展开该主机记忆，
/// 便于从终端页/主机详情页深链进入。
class HostMemoryPage extends ConsumerStatefulWidget {
  final String? initialHostId;

  const HostMemoryPage({super.key, this.initialHostId});

  @override
  ConsumerState<HostMemoryPage> createState() => _HostMemoryPageState();
}

class _HostMemoryPageState extends ConsumerState<HostMemoryPage> {
  String? _hostId;

  @override
  void initState() {
    super.initState();
    _hostId = widget.initialHostId;
  }

  /// 把一条记忆晋升为内部规范：打开规范编辑器并预填。
  ///
  /// 记忆是"沉淀的事实"，规范是"必须遵守的约束"——晋升需用户手动完成，
  /// 模型无权直接把一条事实变成硬约束（见设计文档 §3.2）。
  Future<void> _promote(HostMemory m) async {
    final scope = _hostId == 'local' || _hostId == null
        ? KnowledgeRuleScope.global
        : KnowledgeRuleScope.host;
    final prefill = KnowledgeRule.create(
      id: '',
      title: m.memKey,
      content: m.content,
      scope: scope,
      hostId: scope == KnowledgeRuleScope.host ? _hostId : null,
      strict: false,
    );
    await showKnowledgeRuleEditor(
      context,
      rule: prefill,
      onSave: (rule) {
        ref.read(knowledgeRulesProvider.notifier).addRule(rule);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final hosts = HostsDao.cached;
    // 'local' 作为隐式的第一项：本地会话也会积累构建/部署记忆。
    final entries = <_HostEntry>[
      _HostEntry(
        hostId: 'local',
        title: UiText.t('本机', 'Local machine'),
        subtitle: UiText.t('本地终端会话', 'Local terminal session'),
        group: null,
      ),
      ...hosts.map((h) => _HostEntry(
            hostId: h.id,
            title: h.name,
            subtitle: h.displayAddress,
            group: h.group,
          )),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text(_hostId == null
            ? UiText.t('主机记忆', 'Host memory')
            : UiText.t('主机记忆 · ${
                entries
                        .firstWhere((e) => e.hostId == _hostId,
                            orElse: () => entries.first)
                        .title
              }', 'Host memory')),
        leading: _hostId != null
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () => setState(() => _hostId = null),
              )
            : null,
      ),
      // v4 §5：一级页大面积底铺仪表网格。
      body: GridBackground(
        major: true,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: _hostId == null
                ? _buildHostPicker(tc, entries)
                : HostMemoryPanel(
                    hostId: _hostId!,
                    group: entries
                        .firstWhere((e) => e.hostId == _hostId,
                            orElse: () => entries.first)
                        .group,
                    onPromoteToRule: _promote,
                  ),
          ),
        ),
      ),
    );
  }

  Widget _buildHostPicker(ThemeColors tc, List<_HostEntry> entries) {
    return ListView.separated(
      padding: const EdgeInsets.all(pStandard),
      itemCount: entries.length,
      separatorBuilder: (_, __) => const SizedBox(height: pSmall),
      itemBuilder: (context, i) {
        final e = entries[i];
        return Card(
          elevation: 0,
          margin: EdgeInsets.zero,
          color: tc.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rCard),
            side: BorderSide(color: tc.border),
          ),
          child: ListTile(
          leading: Icon(
              e.hostId == 'local' ? Icons.computer : Icons.dns_outlined,
              color: tc.run,
              size: 20),
          title: Text(e.title, style: TextStyle(color: tc.textMain)),
          subtitle: Text(e.subtitle,
              style: TextStyle(color: tc.textSub, fontSize: fSmall)),
          trailing: const Icon(Icons.chevron_right, size: 18),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(rSmall),
            side: BorderSide(color: tc.border),
          ),
          onTap: () => setState(() => _hostId = e.hostId),
          ),
        );
      },
    );
  }
}

class _HostEntry {
  final String hostId;
  final String title;
  final String subtitle;
  final String? group;
  const _HostEntry({
    required this.hostId,
    required this.title,
    required this.subtitle,
    required this.group,
  });
}