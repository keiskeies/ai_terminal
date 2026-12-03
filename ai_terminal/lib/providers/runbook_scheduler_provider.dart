import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/db_init.dart';
import '../models/runbook.dart';
import '../models/runbook_schedule.dart';
import '../services/agent_logger.dart' show agentLogger;
import '../services/runbook_scheduler.dart';
import 'agent_provider.dart';
import 'terminal_provider.dart';

/// 全局定时 Runbook 调度器
///
/// 在 App 启动时由 AISTerminalApp watch 一次，随 ProviderScope 存活。
/// 执行器只复用已连接终端（冷启动会恢复打开的标签并自动重连），
/// 不另建 SSH 连接：定时巡检失败时如实记录“主机未连接”，不做静默跳过。
final runbookSchedulerProvider = Provider<RunbookScheduler>((ref) {
  final scheduler = RunbookScheduler(
    executorResolver: (hostId) {
      final tabs = ref.read(terminalProvider).tabs;
      for (final tab in tabs) {
        if (!tab.isConnected) continue;
        if (hostId == 'local' && tab.isLocal) {
          return tab.localService;
        }
        if (hostId != 'local' && !tab.isLocal && tab.hostId == hostId) {
          return tab.service;
        }
      }
      return null;
    },
    agentStarter: (Runbook runbook, RunbookSchedule schedule, String content) async {
      final tabs = ref.read(terminalProvider).tabs;
      final preferred =
          schedule.hostIds.isNotEmpty ? schedule.hostIds.first : null;
      TerminalTab? tab;
      if (preferred != null) {
        for (final t in tabs) {
          if (!t.isConnected) continue;
          final matches = preferred == 'local' ? t.isLocal : (!t.isLocal && t.hostId == preferred);
          if (matches) {
            tab = t;
            break;
          }
        }
      }
      tab ??= ref.read(terminalProvider).activeTab;
      if (tab == null || !tab.isConnected) {
        return AgentStartOutcome.noExecutor;
      }
      if (ref.read(agentProvider).isRunning) {
        return AgentStartOutcome.busy;
      }
      final executor = tab.isLocal ? tab.localService : tab.service;
      if (executor == null) return AgentStartOutcome.noExecutor;
      try {
        ref
            .read(agentProvider.notifier)
            .setExecutor(executor, hostId: tab.hostId, tabId: tab.id);
        await ref.read(agentProvider.notifier).startTask(content);
        return AgentStartOutcome.started;
      } catch (e) {
        agentLogger.warn('RunbookScheduler', '启动定时 Agent 任务失败: $e');
        return AgentStartOutcome.failed;
      }
    },
  );
  // 真实 App 在 runApp 前已完成 DbInit.init；Widget 测试不初始化 DB，
  // 此时不要启动定时器（否则测试会因 pending timer 失败）。
  if (DbInit.isInitialized) {
    scheduler.start();
    ref.onDispose(scheduler.stop);
  }
  return scheduler;
});
